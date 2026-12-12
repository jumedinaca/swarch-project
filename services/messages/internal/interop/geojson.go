// Package interop implementa el Interoperability Adapter / Anti-Corruption
// Layer de messages (Prototype 4, escenario de interoperabilidad):
//
//   - Salida: traduce el modelo interno de mensajes a GeoJSON (RFC 7946).
//   - Entrada: valida eventos externos CloudEvents v1.0 cuyo "data" es un
//     GeoJSON Feature y los traduce al modelo canónico de messages.
//
// El paquete no conoce PostGIS ni RabbitMQ: solo traduce y valida. El esquema
// de la base de datos no cambia.
package interop

import (
	"math"
	"mime"
	"net/http"
	"strconv"
	"strings"
	"time"

	"messages/internal/domain"
)

const (
	// MediaTypeGeoJSON es el media type registrado por RFC 7946 (sección 12).
	MediaTypeGeoJSON = "application/geo+json"
	// MediaTypeJSON es el formato propietario existente de la API.
	MediaTypeJSON = "application/json"
)

// FeatureCollection es un objeto GeoJSON "FeatureCollection" (RFC 7946 §3.3).
type FeatureCollection struct {
	Type     string    `json:"type"`
	Features []Feature `json:"features"`
}

// Feature es un objeto GeoJSON "Feature" (RFC 7946 §3.2).
type Feature struct {
	Type       string            `json:"type"`
	ID         string            `json:"id"`
	Geometry   Point             `json:"geometry"`
	Properties MessageProperties `json:"properties"`
}

// Point es una geometría GeoJSON "Point" (RFC 7946 §3.1.2). Las coordenadas
// van en orden [longitude, latitude] (RFC 7946 §3.1.1), WGS 84.
type Point struct {
	Type        string    `json:"type"`
	Coordinates []float64 `json:"coordinates"`
}

// MessageProperties son las propiedades estandarizadas de cada Feature.
// Usan los mismos nombres (snake_case) que la API JSON de messages.
type MessageProperties struct {
	SenderID         string  `json:"sender_id"`
	Content          string  `json:"content"`
	Status           string  `json:"status"`
	ModerationStatus *string `json:"moderation_status"`
	Version          int32   `json:"version"`
	CreatedAt        string  `json:"created_at"`
	UpdatedAt        string  `json:"updated_at"`
}

// ToFeatureCollection traduce mensajes internos a un FeatureCollection
// RFC 7946. Una lista vacía o nil produce "features": [] (nunca null).
func ToFeatureCollection(messages []*domain.Message) FeatureCollection {
	features := make([]Feature, 0, len(messages))
	for _, message := range messages {
		if message == nil {
			continue
		}
		features = append(features, ToFeature(message))
	}
	return FeatureCollection{
		Type:     "FeatureCollection",
		Features: features,
	}
}

// ToFeature traduce un mensaje interno a un Feature con geometría Point.
func ToFeature(message *domain.Message) Feature {
	var moderationStatus *string
	if message.ModerationStatus != nil && *message.ModerationStatus != "" {
		value := string(*message.ModerationStatus)
		moderationStatus = &value
	}

	return Feature{
		Type: "Feature",
		ID:   message.ID.String(),
		Geometry: Point{
			Type: "Point",
			Coordinates: []float64{
				roundCoordinate(message.Location.Longitude),
				roundCoordinate(message.Location.Latitude),
			},
		},
		Properties: MessageProperties{
			SenderID:         message.SenderID.String(),
			Content:          message.Content,
			Status:           string(message.Status),
			ModerationStatus: moderationStatus,
			Version:          message.Version,
			CreatedAt:        formatTime(message.CreatedAt),
			UpdatedAt:        formatTime(message.UpdatedAt),
		},
	}
}

// roundCoordinate deja 7 decimales (~1 cm). RFC 7946 §11.2 recomienda no
// publicar más precisión de la que tiene el dato.
func roundCoordinate(value float64) float64 {
	return math.Round(value*1e7) / 1e7
}

func formatTime(value time.Time) string {
	if value.IsZero() {
		return ""
	}
	return value.UTC().Format(time.RFC3339Nano)
}

// NegotiationError indica un parámetro ?format= no soportado.
type NegotiationError struct {
	Format string
}

func (e *NegotiationError) Error() string {
	return "unsupported format " + strconv.Quote(e.Format) + "; use json or geojson"
}

// WantsGeoJSON decide el formato de respuesta de GET /messages/nearby:
//
//  1. ?format=geojson fuerza GeoJSON y ?format=json fuerza el JSON propietario
//     (el parámetro gana sobre Accept, útil para clientes que no pueden
//     enviar cabeceras, como un enlace en QGIS).
//  2. Sin ?format, se usa GeoJSON si Accept incluye application/geo+json con
//     una calidad (q) mayor que 0 y no menor que la de cualquier otro tipo
//     aceptable.
//  3. En cualquier otro caso se responde el JSON propietario de siempre, para
//     no romper a los clientes existentes.
func WantsGeoJSON(r *http.Request) (bool, error) {
	if format, present := r.URL.Query()["format"]; present {
		value := ""
		if len(format) > 0 {
			value = strings.ToLower(strings.TrimSpace(format[0]))
		}
		switch value {
		case "geojson":
			return true, nil
		case "json":
			return false, nil
		default:
			return false, &NegotiationError{Format: value}
		}
	}

	return acceptPrefersGeoJSON(r.Header.Values("Accept")), nil
}

func acceptPrefersGeoJSON(headerValues []string) bool {
	geoQuality := -1.0
	otherQuality := -1.0

	for _, headerValue := range headerValues {
		for _, part := range strings.Split(headerValue, ",") {
			part = strings.TrimSpace(part)
			if part == "" {
				continue
			}
			mediaType, params, err := mime.ParseMediaType(part)
			if err != nil {
				continue
			}

			quality := 1.0
			if rawQuality, ok := params["q"]; ok {
				parsed, err := strconv.ParseFloat(rawQuality, 64)
				if err != nil || parsed < 0 || parsed > 1 {
					continue
				}
				quality = parsed
			}

			if mediaType == MediaTypeGeoJSON {
				geoQuality = math.Max(geoQuality, quality)
			} else {
				otherQuality = math.Max(otherQuality, quality)
			}
		}
	}

	return geoQuality > 0 && geoQuality >= otherQuality
}
