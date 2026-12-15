package handler

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"strconv"
	"time"

	"github.com/google/uuid"

	"messages/internal/domain"
	"messages/internal/interop"
	"messages/internal/middleware"
	"messages/internal/service"
)

const (
	problemMediaType = "application/problem+json"

	// processingRetryAfterSeconds se sugiere al cliente si reenvía un evento
	// cuyo primer intento todavía se está procesando.
	processingRetryAfterSeconds = 1

	// idempotencyTimeout acota cada operación sobre Redis para que una caída
	// de Redis no retrase la ingesta (fail-open).
	idempotencyTimeout = 300 * time.Millisecond
)

// InteropHandler expone la ingesta estándar POST /interop/events
// (CloudEvents v1.0 + GeoJSON Feature).
type InteropHandler struct {
	service     *service.MessageService
	idempotency interop.IdempotencyStore
}

// NewInteropHandler crea el handler. idempotency puede ser nil: en ese caso no
// se deduplican eventos repetidos.
func NewInteropHandler(service *service.MessageService, idempotency interop.IdempotencyStore) *InteropHandler {
	return &InteropHandler{
		service:     service,
		idempotency: idempotency,
	}
}

// InteropEventAccepted es la respuesta 202 (o 200 si el evento ya se había recibido).
type InteropEventAccepted struct {
	MessageID        string `json:"messageId"`
	Status           string `json:"status"`
	ModerationStatus string `json:"moderationStatus,omitempty"`
	EventID          string `json:"eventId"`
	EventSource      string `json:"eventSource"`
	EventType        string `json:"eventType"`
	Duplicate        bool   `json:"duplicate"`
}

// ProblemDetails sigue RFC 9457 (Problem Details for HTTP APIs).
type ProblemDetails struct {
	Type       string   `json:"type"`
	Title      string   `json:"title"`
	Status     int      `json:"status"`
	Detail     string   `json:"detail"`
	Violations []string `json:"violations,omitempty"`
}

// IngestEvent valida el CloudEvent, lo traduce al modelo canónico de messages
// y crea el mensaje en estado PENDING; CreateMessage publica
// message.submitted.v1 hacia RabbitMQ para iniciar la moderación.
func (h *InteropHandler) IngestEvent(w http.ResponseWriter, r *http.Request) {
	userID, ok := middleware.UserIDFromContext(r.Context())
	if !ok {
		writeProblem(w, http.StatusUnauthorized, "invalid user id", nil)
		return
	}

	if !interop.IsSupportedEventContentType(r.Header.Get("Content-Type")) {
		writeProblem(w, http.StatusUnsupportedMediaType,
			"Content-Type must be "+interop.MediaTypeCloudEvents+" (structured mode) or "+interop.MediaTypeJSON, nil)
		return
	}

	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, interop.MaxEventBytes))
	if err != nil {
		var maxBytesErr *http.MaxBytesError
		if errors.As(err, &maxBytesErr) {
			writeProblem(w, http.StatusRequestEntityTooLarge,
				"event must not exceed "+strconv.Itoa(interop.MaxEventBytes)+" bytes", nil)
			return
		}
		writeProblem(w, http.StatusBadRequest, "could not read request body", nil)
		return
	}

	external, err := interop.ParseExternalMessageEvent(body)
	if err != nil {
		var parseErr *interop.ParseError
		var validationErr *interop.ValidationError
		switch {
		case errors.As(err, &parseErr):
			writeProblem(w, http.StatusBadRequest, parseErr.Detail, nil)
		case errors.As(err, &validationErr):
			writeProblem(w, http.StatusUnprocessableEntity,
				"the event does not satisfy CloudEvents v1.0 / GeoJSON RFC 7946", validationErr.Violations)
		default:
			writeProblem(w, http.StatusBadRequest, err.Error(), nil)
		}
		return
	}

	key := interop.IdempotencyKey(external.Source, external.EventID)
	reserved := false
	if h.idempotency != nil {
		ctx, cancel := context.WithTimeout(r.Context(), idempotencyTimeout)
		created, err := h.idempotency.SetNX(ctx, key, interop.ProcessingMarker(), interop.IdempotencyTTL)
		cancel()

		switch {
		case err != nil:
			// Fail-open: sin Redis se procesa el evento sin deduplicar.
			slog.Warn("Interop idempotency store unavailable; processing without deduplication",
				"error", err, "ceId", external.EventID, "ceSource", external.Source)
		case created:
			reserved = true
		default:
			h.respondDuplicate(w, r, key, external)
			return
		}
	}

	message, err := h.service.CreateMessage(r.Context(), &domain.Message{
		SenderID: userID,
		Content:  external.Content,
		Location: domain.Location{
			Latitude:  external.Latitude,
			Longitude: external.Longitude,
		},
	})
	if err != nil {
		if reserved {
			h.releaseReservation(key)
		}
		slog.Error("Failed to create message from interop event",
			"error", err, "ceId", external.EventID, "ceSource", external.Source)
		writeProblem(w, http.StatusInternalServerError, "the event could not be stored; retry later", nil)
		return
	}

	if reserved {
		ctx, cancel := context.WithTimeout(context.WithoutCancel(r.Context()), idempotencyTimeout)
		if err := h.idempotency.SetEX(ctx, key, []byte(message.ID.String()), interop.IdempotencyTTL); err != nil {
			slog.Warn("Could not record interop event id", "error", err, "ceId", external.EventID)
		}
		cancel()
	}

	slog.Info("Interop event accepted",
		"ceId", external.EventID,
		"ceSource", external.Source,
		"ceType", external.Type,
		"messageId", message.ID,
	)

	response := InteropEventAccepted{
		MessageID:   message.ID.String(),
		Status:      string(message.Status),
		EventID:     external.EventID,
		EventSource: external.Source,
		EventType:   external.Type,
	}
	if message.ModerationStatus != nil {
		response.ModerationStatus = string(*message.ModerationStatus)
	}

	w.Header().Set("Location", "/api/messages/"+message.ID.String())
	writeJSON(w, http.StatusAccepted, response)
}

// respondDuplicate responde a un evento (source + id) que ya se había recibido.
func (h *InteropHandler) respondDuplicate(w http.ResponseWriter, r *http.Request, key string, external *interop.ExternalMessage) {
	ctx, cancel := context.WithTimeout(r.Context(), idempotencyTimeout)
	value, found, err := h.idempotency.Get(ctx, key)
	cancel()

	if err != nil || !found || interop.IsProcessingMarker(value) {
		w.Header().Set("Retry-After", strconv.Itoa(processingRetryAfterSeconds))
		writeProblem(w, http.StatusConflict,
			"an event with the same source and id is still being processed", nil)
		return
	}

	messageID, err := uuid.Parse(string(value))
	if err != nil {
		w.Header().Set("Retry-After", strconv.Itoa(processingRetryAfterSeconds))
		writeProblem(w, http.StatusConflict,
			"an event with the same source and id was already received", nil)
		return
	}

	w.Header().Set("Location", "/api/messages/"+messageID.String())
	writeJSON(w, http.StatusOK, InteropEventAccepted{
		MessageID:   messageID.String(),
		Status:      "DUPLICATE",
		EventID:     external.EventID,
		EventSource: external.Source,
		EventType:   external.Type,
		Duplicate:   true,
	})
}

func (h *InteropHandler) releaseReservation(key string) {
	ctx, cancel := context.WithTimeout(context.Background(), idempotencyTimeout)
	defer cancel()
	if err := h.idempotency.Del(ctx, key); err != nil {
		slog.Warn("Could not release interop idempotency key", "error", err)
	}
}

func writeJSON(w http.ResponseWriter, status int, value any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(value)
}

func writeProblem(w http.ResponseWriter, status int, detail string, violations []string) {
	w.Header().Set("Content-Type", problemMediaType)
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(ProblemDetails{
		Type:       "about:blank",
		Title:      http.StatusText(status),
		Status:     status,
		Detail:     detail,
		Violations: violations,
	})
}
