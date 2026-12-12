package handler

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"messages/internal/domain"
	"messages/internal/interop"
	"messages/internal/middleware"
	"messages/internal/service"
)

// interopRepository simula el INSERT de PostGIS: asigna id y estado PENDING.
type interopRepository struct {
	fakeRepository
	created []*domain.Message
	fail    bool
}

func (r *interopRepository) Create(ctx context.Context, message *domain.Message) (*domain.Message, error) {
	if r.fail {
		return nil, errors.New("database unavailable")
	}
	pending := domain.ModerationPending
	stored := *message
	stored.ID = uuid.New()
	stored.Status = domain.StatusPending
	stored.ModerationStatus = &pending
	stored.Version = 1
	r.created = append(r.created, &stored)
	return &stored, nil
}

type fakeIdempotencyStore struct {
	data map[string][]byte
	err  error
}

func newFakeIdempotencyStore() *fakeIdempotencyStore {
	return &fakeIdempotencyStore{data: map[string][]byte{}}
}

func (s *fakeIdempotencyStore) SetNX(ctx context.Context, key string, value []byte, ttl time.Duration) (bool, error) {
	if s.err != nil {
		return false, s.err
	}
	if _, exists := s.data[key]; exists {
		return false, nil
	}
	s.data[key] = value
	return true, nil
}

func (s *fakeIdempotencyStore) Get(ctx context.Context, key string) ([]byte, bool, error) {
	if s.err != nil {
		return nil, false, s.err
	}
	value, ok := s.data[key]
	return value, ok, nil
}

func (s *fakeIdempotencyStore) SetEX(ctx context.Context, key string, value []byte, ttl time.Duration) error {
	if s.err != nil {
		return s.err
	}
	s.data[key] = value
	return nil
}

func (s *fakeIdempotencyStore) Del(ctx context.Context, key string) error {
	if s.err != nil {
		return s.err
	}
	delete(s.data, key)
	return nil
}

const validCloudEvent = `{
  "specversion": "1.0",
  "id": "evt-42",
  "source": "urn:geopicto:partner:alerts-bogota",
  "type": "co.geopicto.interop.message.v1",
  "time": "2026-12-12T15:04:05Z",
  "datacontenttype": "application/geo+json",
  "data": {
    "type": "Feature",
    "geometry": {"type": "Point", "coordinates": [-74.0834, 4.6371]},
    "properties": {"content": "Cierre vial en la calle 26"}
  }
}`

func newInteropService(repo *interopRepository) *service.MessageService {
	return service.NewMessageService(repo, nil, 10*time.Second, 5*time.Second, true, false)
}

func postEvent(h *InteropHandler, userID uuid.UUID, contentType, body string) *httptest.ResponseRecorder {
	req := httptest.NewRequest(http.MethodPost, "/interop/events", strings.NewReader(body))
	if contentType != "" {
		req.Header.Set("Content-Type", contentType)
	}
	req = req.WithContext(middleware.WithUserID(req.Context(), userID))
	rec := httptest.NewRecorder()
	h.IngestEvent(rec, req)
	return rec
}

func TestIngestEventAcceptsValidCloudEvent(t *testing.T) {
	repo := &interopRepository{}
	h := NewInteropHandler(newInteropService(repo), nil)
	userID := uuid.New()

	rec := postEvent(h, userID, "application/cloudevents+json", validCloudEvent)
	if rec.Code != http.StatusAccepted {
		t.Fatalf("status = %d, want 202 (body: %s)", rec.Code, rec.Body.String())
	}
	if len(repo.created) != 1 {
		t.Fatalf("created = %d, want 1", len(repo.created))
	}
	created := repo.created[0]
	if created.SenderID != userID || created.Content != "Cierre vial en la calle 26" ||
		created.Location.Latitude != 4.6371 || created.Location.Longitude != -74.0834 {
		t.Fatalf("translated message = %+v", created)
	}

	var body InteropEventAccepted
	if err := json.Unmarshal(rec.Body.Bytes(), &body); err != nil {
		t.Fatal(err)
	}
	if body.MessageID != created.ID.String() || body.Status != "PENDING" || body.EventID != "evt-42" || body.Duplicate {
		t.Fatalf("response = %+v", body)
	}
	if got := rec.Header().Get("Location"); got != "/api/messages/"+created.ID.String() {
		t.Fatalf("Location = %q", got)
	}
}

func TestIngestEventRejectsWithoutTouchingDatabase(t *testing.T) {
	cases := []struct {
		name        string
		contentType string
		body        string
		want        int
	}{
		{"malformed json", "application/cloudevents+json", `{"specversion":`, http.StatusBadRequest},
		{"json array", "application/json", `[{"specversion":"1.0"}]`, http.StatusBadRequest},
		{"invalid envelope", "application/cloudevents+json", `{"specversion":"1.0"}`, http.StatusUnprocessableEntity},
		{"invalid geometry", "application/cloudevents+json", strings.Replace(validCloudEvent, `[-74.0834, 4.6371]`, `[-74.0834, 400]`, 1), http.StatusUnprocessableEntity},
		{"unsupported content type", "text/plain", validCloudEvent, http.StatusUnsupportedMediaType},
		{"missing content type", "", validCloudEvent, http.StatusUnsupportedMediaType},
		{"too large", "application/json", `{"x":"` + strings.Repeat("a", interop.MaxEventBytes) + `"}`, http.StatusRequestEntityTooLarge},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			repo := &interopRepository{}
			h := NewInteropHandler(newInteropService(repo), nil)
			rec := postEvent(h, uuid.New(), tc.contentType, tc.body)
			if rec.Code != tc.want {
				t.Fatalf("status = %d, want %d (body: %s)", rec.Code, tc.want, rec.Body.String())
			}
			if got := rec.Header().Get("Content-Type"); got != "application/problem+json" {
				t.Fatalf("Content-Type = %q, want application/problem+json", got)
			}
			if len(repo.created) != 0 {
				t.Fatal("an invalid event must not create a message")
			}
		})
	}
}

func TestIngestEventReportsViolations(t *testing.T) {
	repo := &interopRepository{}
	h := NewInteropHandler(newInteropService(repo), nil)
	rec := postEvent(h, uuid.New(), "application/cloudevents+json", `{"specversion":"1.0","id":"x"}`)
	var problem ProblemDetails
	if err := json.Unmarshal(rec.Body.Bytes(), &problem); err != nil {
		t.Fatal(err)
	}
	if problem.Status != http.StatusUnprocessableEntity || len(problem.Violations) < 3 {
		t.Fatalf("problem = %+v", problem)
	}
}

func TestIngestEventDeduplicatesBySourceAndID(t *testing.T) {
	repo := &interopRepository{}
	store := newFakeIdempotencyStore()
	h := NewInteropHandler(newInteropService(repo), store)
	userID := uuid.New()

	first := postEvent(h, userID, "application/cloudevents+json", validCloudEvent)
	second := postEvent(h, userID, "application/cloudevents+json", validCloudEvent)

	if first.Code != http.StatusAccepted || second.Code != http.StatusOK {
		t.Fatalf("status = %d then %d, want 202 then 200", first.Code, second.Code)
	}
	if len(repo.created) != 1 {
		t.Fatalf("created = %d, want 1 (duplicate must not create)", len(repo.created))
	}
	var body InteropEventAccepted
	_ = json.Unmarshal(second.Body.Bytes(), &body)
	if !body.Duplicate || body.MessageID != repo.created[0].ID.String() {
		t.Fatalf("duplicate response = %+v", body)
	}

	// Mismo id desde otra fuente: es otro evento.
	other := strings.Replace(validCloudEvent, "alerts-bogota", "alerts-medellin", 1)
	if rec := postEvent(h, userID, "application/cloudevents+json", other); rec.Code != http.StatusAccepted {
		t.Fatalf("other source status = %d, want 202", rec.Code)
	}
}

func TestIngestEventInFlightDuplicateReturnsConflict(t *testing.T) {
	repo := &interopRepository{}
	store := newFakeIdempotencyStore()
	store.data[interop.IdempotencyKey("urn:geopicto:partner:alerts-bogota", "evt-42")] = interop.ProcessingMarker()
	h := NewInteropHandler(newInteropService(repo), store)

	rec := postEvent(h, uuid.New(), "application/cloudevents+json", validCloudEvent)
	if rec.Code != http.StatusConflict || rec.Header().Get("Retry-After") == "" {
		t.Fatalf("status = %d Retry-After=%q, want 409 with Retry-After", rec.Code, rec.Header().Get("Retry-After"))
	}
	if len(repo.created) != 0 {
		t.Fatal("in-flight duplicate must not create a message")
	}
}

func TestIngestEventFailOpenWhenStoreUnavailable(t *testing.T) {
	repo := &interopRepository{}
	store := newFakeIdempotencyStore()
	store.err = errors.New("redis down")
	h := NewInteropHandler(newInteropService(repo), store)

	if rec := postEvent(h, uuid.New(), "application/cloudevents+json", validCloudEvent); rec.Code != http.StatusAccepted {
		t.Fatalf("status = %d, want 202 (fail-open)", rec.Code)
	}
}

func TestIngestEventReleasesReservationWhenCreateFails(t *testing.T) {
	repo := &interopRepository{fail: true}
	store := newFakeIdempotencyStore()
	h := NewInteropHandler(newInteropService(repo), store)

	if rec := postEvent(h, uuid.New(), "application/cloudevents+json", validCloudEvent); rec.Code != http.StatusInternalServerError {
		t.Fatalf("status = %d, want 500", rec.Code)
	}
	if len(store.data) != 0 {
		t.Fatal("reservation must be released so the sender can retry")
	}

	repo.fail = false
	if rec := postEvent(h, uuid.New(), "application/cloudevents+json", validCloudEvent); rec.Code != http.StatusAccepted {
		t.Fatalf("retry status = %d, want 202", rec.Code)
	}
}

func TestGetNearbyMessagesGeoJSONNegotiation(t *testing.T) {
	msg := &domain.Message{
		ID:       uuid.New(),
		SenderID: uuid.New(),
		Content:  "Hola UNAL",
		Location: domain.Location{Latitude: 4.6371, Longitude: -74.0834},
		Status:   domain.StatusPublished,
	}
	repo := &fakeRepository{nearby: []*domain.Message{msg}}
	h := NewMessageHandler(newTestService(repo))

	for _, tc := range []struct {
		name, url, accept, wantType string
		wantStatus                  int
	}{
		{"query param", "/messages/nearby?lat=4.6371&lng=-74.0834&radius=500&format=geojson", "", "application/geo+json", 200},
		{"accept header", "/messages/nearby?lat=4.6371&lng=-74.0834&radius=500", "application/geo+json", "application/geo+json", 200},
		{"default json", "/messages/nearby?lat=4.6371&lng=-74.0834&radius=500", "", "application/json", 200},
		{"bad format", "/messages/nearby?lat=4.6371&lng=-74.0834&radius=500&format=kml", "", "", 400},
	} {
		t.Run(tc.name, func(t *testing.T) {
			req := httptest.NewRequest(http.MethodGet, tc.url, nil)
			if tc.accept != "" {
				req.Header.Set("Accept", tc.accept)
			}
			rec := httptest.NewRecorder()
			h.GetNearbyMessages(rec, req)

			if rec.Code != tc.wantStatus {
				t.Fatalf("status = %d, want %d (body: %s)", rec.Code, tc.wantStatus, rec.Body.String())
			}
			if rec.Header().Get("Vary") != "Accept" {
				t.Fatalf("Vary = %q, want Accept", rec.Header().Get("Vary"))
			}
			if tc.wantStatus != 200 {
				return
			}
			if got := rec.Header().Get("Content-Type"); got != tc.wantType {
				t.Fatalf("Content-Type = %q, want %q", got, tc.wantType)
			}
			if tc.wantType != "application/geo+json" {
				return
			}
			var collection interop.FeatureCollection
			if err := json.Unmarshal(rec.Body.Bytes(), &collection); err != nil {
				t.Fatal(err)
			}
			if collection.Type != "FeatureCollection" || len(collection.Features) != 1 ||
				collection.Features[0].Geometry.Coordinates[0] != -74.0834 ||
				collection.Features[0].Geometry.Coordinates[1] != 4.6371 {
				t.Fatalf("collection = %+v", collection)
			}
		})
	}
}
