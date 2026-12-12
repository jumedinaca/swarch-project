package interop

import (
	"encoding/json"
	"errors"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"messages/internal/domain"
)

func TestToFeatureCollectionFollowsRFC7946(t *testing.T) {
	moderation := domain.ModerationAllow
	message := &domain.Message{
		ID:               uuid.MustParse("11111111-1111-1111-1111-111111111111"),
		SenderID:         uuid.MustParse("22222222-2222-2222-2222-222222222222"),
		Content:          "Hola UNAL",
		Location:         domain.Location{Latitude: 4.6371, Longitude: -74.0834},
		Status:           domain.StatusPublished,
		ModerationStatus: &moderation,
		Version:          2,
		CreatedAt:        time.Date(2026, 12, 12, 10, 0, 0, 0, time.UTC),
		UpdatedAt:        time.Date(2026, 12, 12, 10, 5, 0, 0, time.UTC),
	}

	raw, err := json.Marshal(ToFeatureCollection([]*domain.Message{message, nil}))
	if err != nil {
		t.Fatal(err)
	}

	var decoded map[string]any
	if err := json.Unmarshal(raw, &decoded); err != nil {
		t.Fatal(err)
	}
	if decoded["type"] != "FeatureCollection" {
		t.Fatalf("type = %v", decoded["type"])
	}
	if _, hasCRS := decoded["crs"]; hasCRS {
		t.Fatal("RFC 7946 removed the crs member")
	}
	features := decoded["features"].([]any)
	if len(features) != 1 {
		t.Fatalf("features = %d, want 1 (nil skipped)", len(features))
	}
	feature := features[0].(map[string]any)
	if feature["type"] != "Feature" || feature["id"] != message.ID.String() {
		t.Fatalf("feature = %v", feature)
	}
	geometry := feature["geometry"].(map[string]any)
	coordinates := geometry["coordinates"].([]any)
	if geometry["type"] != "Point" || coordinates[0] != -74.0834 || coordinates[1] != 4.6371 {
		t.Fatalf("geometry = %v, want Point [lng, lat]", geometry)
	}
	properties := feature["properties"].(map[string]any)
	if properties["content"] != "Hola UNAL" || properties["sender_id"] != message.SenderID.String() ||
		properties["status"] != "PUBLISHED" || properties["moderation_status"] != "ALLOW" ||
		properties["created_at"] != "2026-12-12T10:00:00Z" {
		t.Fatalf("properties = %v", properties)
	}
}

func TestToFeatureCollectionEmptyHasEmptyArray(t *testing.T) {
	raw, _ := json.Marshal(ToFeatureCollection(nil))
	if string(raw) != `{"type":"FeatureCollection","features":[]}` {
		t.Fatalf("got %s", raw)
	}
}

func TestWantsGeoJSON(t *testing.T) {
	cases := []struct {
		name    string
		url     string
		accept  string
		want    bool
		wantErr bool
	}{
		{"default json", "/messages/nearby", "", false, false},
		{"browser accept", "/messages/nearby", "*/*", false, false},
		{"format geojson", "/messages/nearby?format=geojson", "", true, false},
		{"format GeoJSON case", "/messages/nearby?format=GeoJSON", "", true, false},
		{"format json beats accept", "/messages/nearby?format=json", "application/geo+json", false, false},
		{"accept geo+json", "/messages/nearby", "application/geo+json", true, false},
		{"accept geo+json with fallback", "/messages/nearby", "application/geo+json, application/json;q=0.5", true, false},
		{"accept json preferred", "/messages/nearby", "application/json, application/geo+json;q=0.5", false, false},
		{"accept geo+json q=0", "/messages/nearby", "application/geo+json;q=0", false, false},
		{"unsupported format", "/messages/nearby?format=xml", "", false, true},
		{"empty format", "/messages/nearby?format=", "", false, true},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			req := httptest.NewRequest("GET", tc.url, nil)
			if tc.accept != "" {
				req.Header.Set("Accept", tc.accept)
			}
			got, err := WantsGeoJSON(req)
			if (err != nil) != tc.wantErr || got != tc.want {
				t.Fatalf("got (%v, %v), want (%v, err=%v)", got, err, tc.want, tc.wantErr)
			}
		})
	}
}

func validEvent() map[string]any {
	return map[string]any{
		"specversion":     "1.0",
		"id":              "evt-0001",
		"source":          "urn:geopicto:partner:alerts-bogota",
		"type":            ExternalMessageEventType,
		"time":            "2026-12-12T15:04:05Z",
		"datacontenttype": "application/geo+json",
		"subject":         "alert/road-closure",
		"partnerref":      "ABC-123",
		"data": map[string]any{
			"type": "Feature",
			"geometry": map[string]any{
				"type":        "Point",
				"coordinates": []any{-74.0834, 4.6371},
			},
			"properties": map[string]any{
				"content": "  Cierre vial en la calle 26  ",
			},
		},
	}
}

func mustJSON(t *testing.T, value any) []byte {
	t.Helper()
	raw, err := json.Marshal(value)
	if err != nil {
		t.Fatal(err)
	}
	return raw
}

func TestParseExternalMessageEventValid(t *testing.T) {
	message, err := ParseExternalMessageEvent(mustJSON(t, validEvent()))
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if message.EventID != "evt-0001" || message.Source != "urn:geopicto:partner:alerts-bogota" ||
		message.Type != ExternalMessageEventType || message.Subject != "alert/road-closure" {
		t.Fatalf("context attributes not mapped: %+v", message)
	}
	if message.Latitude != 4.6371 || message.Longitude != -74.0834 {
		t.Fatalf("coordinates = (%v, %v), want lat 4.6371 lng -74.0834", message.Latitude, message.Longitude)
	}
	if message.Content != "Cierre vial en la calle 26" {
		t.Fatalf("content = %q (must be trimmed)", message.Content)
	}
	if !message.Time.Equal(time.Date(2026, 12, 12, 15, 4, 5, 0, time.UTC)) {
		t.Fatalf("time = %v", message.Time)
	}
}

func TestParseExternalMessageEventAcceptsAltitude(t *testing.T) {
	event := validEvent()
	event["data"].(map[string]any)["geometry"].(map[string]any)["coordinates"] = []any{-74.0834, 4.6371, 2600}
	if _, err := ParseExternalMessageEvent(mustJSON(t, event)); err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
}

func TestParseExternalMessageEventRejectsMalformedJSON(t *testing.T) {
	bodies := []string{"", "   ", "not json", "[1,2]", `{"a":`, `{} {}`, "null"}
	for _, body := range bodies {
		_, err := ParseExternalMessageEvent([]byte(body))
		var parseErr *ParseError
		if !errors.As(err, &parseErr) {
			t.Errorf("body %q: err = %v, want *ParseError", body, err)
		}
	}
}

func TestParseExternalMessageEventRejectsInvalidEvents(t *testing.T) {
	cases := map[string]func(event map[string]any){
		"missing specversion":     func(e map[string]any) { delete(e, "specversion") },
		"wrong specversion":       func(e map[string]any) { e["specversion"] = "0.3" },
		"numeric specversion":     func(e map[string]any) { e["specversion"] = 1.0 },
		"missing id":              func(e map[string]any) { delete(e, "id") },
		"empty id":                func(e map[string]any) { e["id"] = "" },
		"missing source":          func(e map[string]any) { delete(e, "source") },
		"bad source":              func(e map[string]any) { e["source"] = "http://[::1" },
		"missing type":            func(e map[string]any) { delete(e, "type") },
		"unknown type":            func(e map[string]any) { e["type"] = "com.example.other" },
		"missing time":            func(e map[string]any) { delete(e, "time") },
		"bad time":                func(e map[string]any) { e["time"] = "12/12/2026" },
		"bad datacontenttype":     func(e map[string]any) { e["datacontenttype"] = "text/xml" },
		"relative dataschema":     func(e map[string]any) { e["dataschema"] = "schemas/feature.json" },
		"empty subject":           func(e map[string]any) { e["subject"] = "" },
		"uppercase extension":     func(e map[string]any) { e["PartnerRef"] = "x" },
		"object extension":        func(e map[string]any) { e["partnerref"] = map[string]any{"a": 1} },
		"data_base64":             func(e map[string]any) { delete(e, "data"); e["data_base64"] = "e30=" },
		"missing data":            func(e map[string]any) { delete(e, "data") },
		"null data":               func(e map[string]any) { e["data"] = nil },
		"data not object":         func(e map[string]any) { e["data"] = "hello" },
		"data not Feature":        func(e map[string]any) { e["data"].(map[string]any)["type"] = "FeatureCollection" },
		"missing geometry":        func(e map[string]any) { delete(e["data"].(map[string]any), "geometry") },
		"polygon geometry":        func(e map[string]any) { geometry(e)["type"] = "Polygon" },
		"one coordinate":          func(e map[string]any) { geometry(e)["coordinates"] = []any{-74.0} },
		"string coordinates":      func(e map[string]any) { geometry(e)["coordinates"] = []any{"-74", "4"} },
		"latitude out of range":   func(e map[string]any) { geometry(e)["coordinates"] = []any{-74.0, 95.0} },
		"longitude out of range":  func(e map[string]any) { geometry(e)["coordinates"] = []any{-190.0, 4.0} },
		"latitude -174 (swapped)": func(e map[string]any) { geometry(e)["coordinates"] = []any{4.6371, -174.0834} },
		"missing properties":      func(e map[string]any) { delete(e["data"].(map[string]any), "properties") },
		"missing content":         func(e map[string]any) { e["data"].(map[string]any)["properties"] = map[string]any{} },
		"blank content":           func(e map[string]any) { properties(e)["content"] = "   " },
		"numeric content":         func(e map[string]any) { properties(e)["content"] = 42 },
		"content too long":        func(e map[string]any) { properties(e)["content"] = strings.Repeat("a", MaxContentRunes+1) },
	}

	for name, mutate := range cases {
		t.Run(name, func(t *testing.T) {
			event := validEvent()
			mutate(event)
			_, err := ParseExternalMessageEvent(mustJSON(t, event))
			var validationErr *ValidationError
			if !errors.As(err, &validationErr) || len(validationErr.Violations) == 0 {
				t.Fatalf("err = %v, want *ValidationError", err)
			}
		})
	}
}

func TestParseExternalMessageEventReportsAllViolations(t *testing.T) {
	event := validEvent()
	delete(event, "id")
	event["specversion"] = "0.3"
	geometry(event)["coordinates"] = []any{-200.0, 100.0}

	_, err := ParseExternalMessageEvent(mustJSON(t, event))
	var validationErr *ValidationError
	if !errors.As(err, &validationErr) || len(validationErr.Violations) != 4 {
		t.Fatalf("err = %v, want 4 violations", err)
	}
}

func TestIsSupportedEventContentType(t *testing.T) {
	cases := map[string]bool{
		"application/cloudevents+json":                true,
		"application/cloudevents+json; charset=UTF-8": true,
		"application/json":                            true,
		"application/json; charset=latin1":            false,
		"application/cloudevents-batch+json":          false,
		"text/plain":                                  false,
		"":                                            false,
	}
	for contentType, want := range cases {
		if got := IsSupportedEventContentType(contentType); got != want {
			t.Errorf("%q = %v, want %v", contentType, got, want)
		}
	}
}

func TestIdempotencyKeyIsStableAndScoped(t *testing.T) {
	a := IdempotencyKey("urn:a", "1")
	if a != IdempotencyKey("urn:a", "1") {
		t.Fatal("key must be deterministic")
	}
	if a == IdempotencyKey("urn:b", "1") || a == IdempotencyKey("urn:a", "2") {
		t.Fatal("key must depend on source and id")
	}
	if !strings.HasPrefix(a, "interop:ce:") {
		t.Fatalf("key %q must be namespaced", a)
	}
}

func geometry(event map[string]any) map[string]any {
	return event["data"].(map[string]any)["geometry"].(map[string]any)
}

func properties(event map[string]any) map[string]any {
	return event["data"].(map[string]any)["properties"].(map[string]any)
}
