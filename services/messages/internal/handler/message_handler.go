package handler

import (
	"encoding/json"
	"net/http"
	"strconv"

	"github.com/google/uuid"

	"messages/internal/domain"
	"messages/internal/interop"
	"messages/internal/middleware"
	"messages/internal/schema"
	"messages/internal/service"
)

type MessageHandler struct {
	service *service.MessageService
}

func NewMessageHandler(
	service *service.MessageService,
) *MessageHandler {
	return &MessageHandler{
		service: service,
	}
}

func (h *MessageHandler) CreateMessage(
	w http.ResponseWriter,
	r *http.Request,
) {
	userID, ok := middleware.UserIDFromContext(r.Context())
	if !ok {
		http.Error(w, "invalid user id", http.StatusUnauthorized)
		return
	}

	var req schema.CreateMessageRequest

	err := json.NewDecoder(r.Body).Decode(&req)
	if err != nil {
		http.Error(
			w,
			"invalid request body",
			http.StatusBadRequest,
		)
		return
	}

	message := &domain.Message{
		SenderID: userID,
		Content:  req.Content,
		Location: domain.Location{
			Latitude:  req.Latitude,
			Longitude: req.Longitude,
		},
	}

	var msg *domain.Message

	msg, err = h.service.CreateMessage(
		r.Context(),
		message,
	)

	if err != nil {
		http.Error(
			w,
			err.Error(),
			http.StatusBadRequest,
		)
		return
	}

	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusCreated)
	json.NewEncoder(w).Encode(msg)
}

func (h *MessageHandler) DeleteMessage(
	w http.ResponseWriter,
	r *http.Request,
) {
	messageID, err := uuid.Parse(r.PathValue("id"))
	if err != nil {
		http.Error(w, "invalid message id", http.StatusBadRequest)
		return
	}

	userID, ok := middleware.UserIDFromContext(r.Context())
	if !ok {
		http.Error(w, "invalid user id", http.StatusUnauthorized)
		return
	}

	err = h.service.DeleteMessage(
		r.Context(),
		messageID,
		userID,
	)

	if err != nil {
		http.Error(w, err.Error(), http.StatusNotFound)
		return
	}

	w.WriteHeader(http.StatusOK)
}

func (h *MessageHandler) GetMessageById(
	w http.ResponseWriter,
	r *http.Request,
) {
	messageID, err := uuid.Parse(r.PathValue("id"))
	if err != nil {
		http.Error(w, "invalid message id", http.StatusBadRequest)
		return
	}

	userID, ok := middleware.UserIDFromContext(r.Context())
	if !ok {
		http.Error(w, "invalid user id", http.StatusUnauthorized)
		return
	}

	message, err := h.service.GetMessageById(
		r.Context(),
		messageID,
		userID,
	)

	if err != nil {
		http.Error(w, err.Error(), http.StatusNotFound)
		return
	}

	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusOK)
	json.NewEncoder(w).Encode(message)
}

func (h *MessageHandler) GetNearbyMessages(
	w http.ResponseWriter,
	r *http.Request,
) {
	query := r.URL.Query()

	// Negociación de contenido (Interoperability Adapter): GeoJSON RFC 7946
	// con ?format=geojson o Accept: application/geo+json; JSON propietario
	// en cualquier otro caso.
	wantsGeoJSON, errFormat := interop.WantsGeoJSON(r)
	w.Header().Add("Vary", "Accept")
	if errFormat != nil {
		http.Error(w, errFormat.Error(), http.StatusBadRequest)
		return
	}

	latitude, errLat := strconv.ParseFloat(query.Get("lat"), 64)
	longitude, errLng := strconv.ParseFloat(query.Get("lng"), 64)
	radius, errRadius := strconv.ParseFloat(query.Get("radius"), 64)

	if errLat != nil || errLng != nil || errRadius != nil {
		http.Error(
			w,
			"lat, lng and radius query parameters are required and must be numbers",
			http.StatusBadRequest,
		)
		return
	}

	var limit int32
	if rawLimit := query.Get("limit"); rawLimit != "" {
		parsedLimit, errLimit := strconv.Atoi(rawLimit)
		if errLimit != nil || parsedLimit <= 0 {
			http.Error(
				w,
				"limit query parameter must be a positive integer",
				http.StatusBadRequest,
			)
			return
		}
		limit = int32(parsedLimit)
	}

	req := schema.NearbyRequest{
		Latitude:  latitude,
		Longitude: longitude,
		Radius:    radius,
		Limit:     limit,
	}

	messages, cacheStatus, err := h.service.GetNearby(
		r.Context(),
		req.Latitude,
		req.Longitude,
		req.Radius,
		req.Limit,
	)

	if err != nil {
		http.Error(
			w,
			err.Error(),
			http.StatusBadRequest,
		)
		return
	}

	if cacheStatus != "" {
		w.Header().Set("X-Cache", cacheStatus)
	}

	if wantsGeoJSON {
		w.Header().Set("Content-Type", interop.MediaTypeGeoJSON)
		w.WriteHeader(http.StatusOK)
		json.NewEncoder(w).Encode(interop.ToFeatureCollection(messages))
		return
	}

	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusOK)

	json.NewEncoder(w).Encode(messages)
}
