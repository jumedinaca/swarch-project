package handler

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"messages/internal/cache"
	"messages/internal/domain"
	"messages/internal/service"
)

type fakeRepository struct {
	nearby                    []*domain.Message
	gotLat, gotLng, gotRadius float64
	gotLimit                  int32
	nearbyCalls               int
	byID                      map[uuid.UUID]*domain.Message
}

func (f *fakeRepository) Create(ctx context.Context, message *domain.Message) (*domain.Message, error) {
	return message, nil
}

func (f *fakeRepository) Update(ctx context.Context, id uuid.UUID, message *domain.Message) (*domain.Message, error) {
	return message, nil
}

func (f *fakeRepository) Delete(ctx context.Context, id uuid.UUID) (*domain.Message, error) {
	if msg, ok := f.byID[id]; ok {
		msg.Status = domain.StatusDeleted
		return msg, nil
	}
	return nil, nil
}

func (f *fakeRepository) GetByID(ctx context.Context, id uuid.UUID) (*domain.Message, error) {
	if msg, ok := f.byID[id]; ok {
		return msg, nil
	}
	return nil, nil
}

func (f *fakeRepository) GetNearby(ctx context.Context, latitude float64, longitude float64, radius float64, limit int32) ([]*domain.Message, error) {
	f.nearbyCalls++
	f.gotLat, f.gotLng, f.gotRadius, f.gotLimit = latitude, longitude, radius, limit
	return f.nearby, nil
}

func (f *fakeRepository) ApplyModerationDecision(
	ctx context.Context,
	id uuid.UUID,
	version int32,
	status domain.MessageStatus,
	moderationStatus domain.ModerationStatus,
	moderationReason string,
) (*domain.Message, error) {
	if msg, ok := f.byID[id]; ok {
		msg.Status = status
		return msg, nil
	}
	return nil, nil
}

func (f *fakeRepository) ListStalePending(ctx context.Context, cutoff time.Time) ([]*domain.Message, error) {
	return nil, nil
}

type fakeMemoryStore struct {
	data     map[string][]byte
	counters map[string]int64
}

func newFakeMemoryStore() *fakeMemoryStore {
	return &fakeMemoryStore{
		data:     make(map[string][]byte),
		counters: make(map[string]int64),
	}
}

func (s *fakeMemoryStore) Ping(ctx context.Context) error { return nil }

func (s *fakeMemoryStore) Get(ctx context.Context, key string) ([]byte, bool, error) {
	v, ok := s.data[key]
	return v, ok, nil
}

func (s *fakeMemoryStore) MGet(ctx context.Context, keys ...string) ([]string, error) {
	out := make([]string, len(keys))
	for i, k := range keys {
		if v, ok := s.counters[k]; ok {
			out[i] = strconv.FormatInt(v, 10)
		}
	}
	return out, nil
}

func (s *fakeMemoryStore) SetEX(ctx context.Context, key string, value []byte, ttl time.Duration) error {
	s.data[key] = append([]byte(nil), value...)
	return nil
}

func (s *fakeMemoryStore) IncrWithTTL(ctx context.Context, key string, ttl time.Duration) (int64, error) {
	s.counters[key]++
	return s.counters[key], nil
}

func newTestService(repo *fakeRepository) *service.MessageService {
	return service.NewMessageService(repo, nil, 10*time.Second, 5*time.Second, true, false)
}

func TestGetNearbyMessagesReadsQueryParametersAndDefaultLimit(t *testing.T) {
	repo := &fakeRepository{nearby: []*domain.Message{}}
	h := NewMessageHandler(newTestService(repo))

	req := httptest.NewRequest(http.MethodGet, "/messages/nearby?lat=4.6371&lng=-74.0834&radius=500", nil)
	rec := httptest.NewRecorder()
	h.GetNearbyMessages(rec, req)

	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200 (body: %s)", rec.Code, rec.Body.String())
	}
	if got := strings.TrimSpace(rec.Body.String()); got != "[]" {
		t.Errorf("body = %q, want []", got)
	}
	if got := rec.Header().Get("X-Cache"); got != cache.StatusBypass {
		t.Errorf("X-Cache = %q, want %q", got, cache.StatusBypass)
	}
	if repo.gotLat != 4.6371 || repo.gotLng != -74.0834 || repo.gotRadius != 500 || repo.gotLimit != service.DefaultNearbyLimit {
		t.Errorf("repository got (%v, %v, %v, %v), want (4.6371, -74.0834, 500, %d)", repo.gotLat, repo.gotLng, repo.gotRadius, repo.gotLimit, service.DefaultNearbyLimit)
	}
}

func TestGetNearbyMessagesAppliesLimitAndClampsMax(t *testing.T) {
	repo := &fakeRepository{nearby: []*domain.Message{}}
	h := NewMessageHandler(newTestService(repo))

	req := httptest.NewRequest(http.MethodGet, "/messages/nearby?lat=4.6371&lng=-74.0834&radius=500&limit=25", nil)
	rec := httptest.NewRecorder()
	h.GetNearbyMessages(rec, req)
	if rec.Code != http.StatusOK || repo.gotLimit != 25 {
		t.Fatalf("status=%d limit=%d, want 200 and 25", rec.Code, repo.gotLimit)
	}

	reqMax := httptest.NewRequest(http.MethodGet, "/messages/nearby?lat=4.6371&lng=-74.0834&radius=500&limit=999", nil)
	recMax := httptest.NewRecorder()
	h.GetNearbyMessages(recMax, reqMax)
	if recMax.Code != http.StatusOK || repo.gotLimit != service.MaxNearbyLimit {
		t.Fatalf("status=%d limit=%d, want 200 and %d", recMax.Code, repo.gotLimit, service.MaxNearbyLimit)
	}
}

func TestGetNearbyMessagesCacheAsideMissThenHitAndInvalidation(t *testing.T) {
	msgID := uuid.New()
	senderID := uuid.New()
	msg := &domain.Message{
		ID:       msgID,
		SenderID: senderID,
		Content:  "Hola UNAL",
		Location: domain.Location{Latitude: 4.6371, Longitude: -74.0834},
		Status:   domain.StatusPublished,
	}
	repo := &fakeRepository{
		nearby: []*domain.Message{msg},
		byID:   map[uuid.UUID]*domain.Message{msgID: msg},
	}
	svc := newTestService(repo)
	svc.SetNearbyCache(cache.NewNearbyCache(newFakeMemoryStore(), 20*time.Second))
	h := NewMessageHandler(svc)

	// 1. Primera consulta -> MISS (consulta PostGIS)
	req1 := httptest.NewRequest(http.MethodGet, "/messages/nearby?lat=4.6371&lng=-74.0834&radius=500", nil)
	rec1 := httptest.NewRecorder()
	h.GetNearbyMessages(rec1, req1)
	if rec1.Code != http.StatusOK || rec1.Header().Get("X-Cache") != cache.StatusMiss {
		t.Fatalf("req1 status=%d X-Cache=%q, want 200 MISS", rec1.Code, rec1.Header().Get("X-Cache"))
	}
	if repo.nearbyCalls != 1 {
		t.Fatalf("repo.nearbyCalls = %d, want 1", repo.nearbyCalls)
	}

	// 2. Segunda consulta dentro de la misma celda espacial -> HIT (sin ir a PostGIS)
	req2 := httptest.NewRequest(http.MethodGet, "/messages/nearby?lat=4.6372&lng=-74.0833&radius=500", nil)
	rec2 := httptest.NewRecorder()
	h.GetNearbyMessages(rec2, req2)
	if rec2.Code != http.StatusOK || rec2.Header().Get("X-Cache") != cache.StatusHit {
		t.Fatalf("req2 status=%d X-Cache=%q, want 200 HIT", rec2.Code, rec2.Header().Get("X-Cache"))
	}
	if repo.nearbyCalls != 1 {
		t.Fatalf("repo.nearbyCalls = %d, want 1 (served from cache)", repo.nearbyCalls)
	}

	// 3. Eliminar mensaje invalida la super-celda -> la siguiente consulta vuelve a ser MISS
	repo.nearby = []*domain.Message{}
	if err := svc.DeleteMessage(context.Background(), msgID, senderID); err != nil {
		t.Fatalf("DeleteMessage failed: %v", err)
	}

	req3 := httptest.NewRequest(http.MethodGet, "/messages/nearby?lat=4.6371&lng=-74.0834&radius=500", nil)
	rec3 := httptest.NewRecorder()
	h.GetNearbyMessages(rec3, req3)
	if rec3.Code != http.StatusOK || rec3.Header().Get("X-Cache") != cache.StatusMiss {
		t.Fatalf("req3 status=%d X-Cache=%q, want 200 MISS after delete", rec3.Code, rec3.Header().Get("X-Cache"))
	}
	if repo.nearbyCalls != 2 {
		t.Fatalf("repo.nearbyCalls = %d, want 2", repo.nearbyCalls)
	}
}

func TestGetNearbyMessagesRejectsMissingOrInvalidParameters(t *testing.T) {
	h := NewMessageHandler(newTestService(&fakeRepository{}))

	for _, query := range []string{
		"",
		"?lat=4.6&lng=-74.08",
		"?lat=abc&lng=-74.08&radius=500",
		"?lat=4.6&lng=-74.08&radius=500&limit=0",
		"?lat=4.6&lng=-74.08&radius=500&limit=-5",
		"?lat=4.6&lng=-74.08&radius=500&limit=abc",
	} {
		req := httptest.NewRequest(http.MethodGet, "/messages/nearby"+query, nil)
		rec := httptest.NewRecorder()
		h.GetNearbyMessages(rec, req)

		if rec.Code != http.StatusBadRequest {
			t.Errorf("query %q: status = %d, want 400", query, rec.Code)
		}
	}
}

func TestGetNearbyMessagesValidatesRange(t *testing.T) {
	h := NewMessageHandler(newTestService(&fakeRepository{}))

	req := httptest.NewRequest(http.MethodGet, "/messages/nearby?lat=91&lng=0&radius=500", nil)
	rec := httptest.NewRecorder()
	h.GetNearbyMessages(rec, req)

	if rec.Code != http.StatusBadRequest {
		t.Errorf("status = %d, want 400", rec.Code)
	}
}
