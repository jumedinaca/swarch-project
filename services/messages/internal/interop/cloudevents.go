package interop

import (
	"bytes"
	"encoding/json"
	"fmt"
	"math"
	"mime"
	"net/url"
	"regexp"
	"strings"
	"time"
	"unicode/utf8"
)

const (
	// MediaTypeCloudEvents es el modo estructurado JSON de CloudEvents v1.0
	// (JSON Event Format, sección 3).
	MediaTypeCloudEvents = "application/cloudevents+json"

	// CloudEventsSpecVersion es la única versión de la especificación aceptada.
	CloudEventsSpecVersion = "1.0"

	// ExternalMessageEventType es el único "type" que acepta el adaptador:
	// un mensaje geolocalizado publicado por una plataforma externa.
	ExternalMessageEventType = "co.geopicto.interop.message.v1"

	// MaxEventBytes acota el tamaño del sobre completo.
	MaxEventBytes = 64 * 1024

	// MaxContentRunes acota el texto del mensaje externo.
	MaxContentRunes = 1000
)

// Los nombres de atributos CloudEvents solo admiten minúsculas y dígitos
// (CloudEvents v1.0, "Attribute Naming Convention").
var attributeNamePattern = regexp.MustCompile(`^[a-z0-9]+$`)

// Atributos de contexto definidos por la especificación (requeridos y opcionales).
var knownAttributes = map[string]bool{
	"specversion":     true,
	"id":              true,
	"source":          true,
	"type":            true,
	"datacontenttype": true,
	"dataschema":      true,
	"subject":         true,
	"time":            true,
}

// ExternalMessage es el modelo canónico que el Anti-Corruption Layer entrega
// al dominio: ya validado y sin rastros del formato externo.
type ExternalMessage struct {
	EventID   string
	Source    string
	Type      string
	Subject   string
	Time      time.Time
	Content   string
	Latitude  float64
	Longitude float64
}

// ParseError es un sobre que no es JSON válido o no es un objeto JSON (400).
type ParseError struct {
	Detail string
}

func (e *ParseError) Error() string { return e.Detail }

// ValidationError agrupa todas las violaciones de CloudEvents v1.0 o de
// RFC 7946 encontradas en un sobre JSON bien formado (422).
type ValidationError struct {
	Violations []string
}

func (e *ValidationError) Error() string {
	return "invalid CloudEvent: " + strings.Join(e.Violations, "; ")
}

// IsSupportedEventContentType indica si el Content-Type de la petición
// corresponde al modo estructurado JSON de CloudEvents. Se acepta también
// application/json porque muchas herramientas no permiten otro valor.
func IsSupportedEventContentType(contentType string) bool {
	if strings.TrimSpace(contentType) == "" {
		return false
	}
	mediaType, params, err := mime.ParseMediaType(contentType)
	if err != nil {
		return false
	}
	if charset, ok := params["charset"]; ok && !strings.EqualFold(charset, "utf-8") {
		return false
	}
	return mediaType == MediaTypeCloudEvents || mediaType == MediaTypeJSON
}

// ParseExternalMessageEvent valida un CloudEvent v1.0 en modo estructurado
// JSON cuyo "data" es un GeoJSON Feature (RFC 7946) con geometría Point, y lo
// traduce a ExternalMessage. Devuelve *ParseError (400) o *ValidationError (422).
func ParseExternalMessageEvent(body []byte) (*ExternalMessage, error) {
	if !utf8.Valid(body) {
		return nil, &ParseError{Detail: "request body must be UTF-8 encoded JSON"}
	}

	trimmed := bytes.TrimSpace(body)
	if len(trimmed) == 0 {
		return nil, &ParseError{Detail: "request body is empty"}
	}
	if trimmed[0] != '{' {
		return nil, &ParseError{Detail: "request body must be a single JSON object (batch mode is not supported)"}
	}

	var envelope map[string]json.RawMessage
	decoder := json.NewDecoder(bytes.NewReader(trimmed))
	if err := decoder.Decode(&envelope); err != nil {
		return nil, &ParseError{Detail: "request body is not valid JSON: " + err.Error()}
	}
	if decoder.More() {
		return nil, &ParseError{Detail: "request body must contain exactly one JSON object"}
	}
	if envelope == nil {
		return nil, &ParseError{Detail: "request body must be a JSON object"}
	}

	v := &validator{}
	message := &ExternalMessage{}

	// --- Atributos requeridos ---
	specVersion, ok := v.requiredString(envelope, "specversion")
	if ok && specVersion != CloudEventsSpecVersion {
		v.addf("specversion must be %q, got %q", CloudEventsSpecVersion, specVersion)
	}

	if id, ok := v.requiredString(envelope, "id"); ok {
		message.EventID = id
	}

	if source, ok := v.requiredString(envelope, "source"); ok {
		if _, err := url.Parse(source); err != nil {
			v.addf("source must be a URI-reference: %v", err)
		} else {
			message.Source = source
		}
	}

	if eventType, ok := v.requiredString(envelope, "type"); ok {
		if eventType != ExternalMessageEventType {
			v.addf("type must be %q, got %q", ExternalMessageEventType, eventType)
		} else {
			message.Type = eventType
		}
	}

	// "time" es opcional en CloudEvents, pero el contrato de GeoPicto lo exige.
	if rawTime, ok := v.requiredString(envelope, "time"); ok {
		parsed, err := time.Parse(time.RFC3339Nano, rawTime)
		if err != nil {
			v.addf("time must be an RFC 3339 timestamp, got %q", rawTime)
		} else {
			message.Time = parsed.UTC()
		}
	}

	// --- Atributos opcionales ---
	if dataContentType, present, ok := v.optionalString(envelope, "datacontenttype"); present && ok {
		mediaType, _, err := mime.ParseMediaType(dataContentType)
		if err != nil {
			v.addf("datacontenttype must be a valid media type (RFC 2046), got %q", dataContentType)
		} else if mediaType != MediaTypeGeoJSON && mediaType != MediaTypeJSON {
			v.addf("datacontenttype must be %q or %q, got %q", MediaTypeGeoJSON, MediaTypeJSON, mediaType)
		}
	}

	if dataSchema, present, ok := v.optionalString(envelope, "dataschema"); present && ok {
		parsed, err := url.Parse(dataSchema)
		if err != nil || !parsed.IsAbs() {
			v.addf("dataschema must be an absolute URI, got %q", dataSchema)
		}
	}

	if subject, present, ok := v.optionalString(envelope, "subject"); present && ok {
		message.Subject = subject
	}

	// --- Atributos de extensión ---
	for name, raw := range envelope {
		if knownAttributes[name] || name == "data" || name == "data_base64" {
			continue
		}
		if !attributeNamePattern.MatchString(name) {
			v.addf("extension attribute name %q must contain only lowercase letters (a-z) and digits (0-9)", name)
			continue
		}
		if !isScalarJSON(raw) {
			v.addf("extension attribute %q must be a string, number, boolean or null", name)
		}
	}

	// --- Datos: GeoJSON Feature ---
	_, hasBase64 := envelope["data_base64"]
	rawData, hasData := envelope["data"]
	switch {
	case hasBase64 && hasData:
		v.add("data and data_base64 are mutually exclusive")
	case hasBase64:
		v.add("data_base64 is not supported; send the GeoJSON Feature as JSON in data")
	case !hasData || isJSONNull(rawData):
		v.add("data is required and must be a GeoJSON Feature (RFC 7946)")
	default:
		validateFeature(v, rawData, message)
	}

	if len(v.violations) > 0 {
		return nil, &ValidationError{Violations: v.violations}
	}
	return message, nil
}

// geoJSONFeatureIn refleja solo los miembros del Feature que el adaptador lee.
type geoJSONFeatureIn struct {
	Type       *string         `json:"type"`
	Geometry   json.RawMessage `json:"geometry"`
	Properties json.RawMessage `json:"properties"`
}

type geoJSONPointIn struct {
	Type        *string         `json:"type"`
	Coordinates json.RawMessage `json:"coordinates"`
}

type featurePropertiesIn struct {
	Content *string `json:"content"`
}

func validateFeature(v *validator, rawData json.RawMessage, message *ExternalMessage) {
	if !isJSONObject(rawData) {
		v.add("data must be a GeoJSON Feature object (RFC 7946 §3.2)")
		return
	}

	var feature geoJSONFeatureIn
	if err := json.Unmarshal(rawData, &feature); err != nil {
		v.addf("data is not a valid GeoJSON Feature: %v", err)
		return
	}
	if feature.Type == nil || *feature.Type != "Feature" {
		v.add(`data.type must be "Feature" (RFC 7946 §3.2)`)
	}

	validatePoint(v, feature.Geometry, message)

	if len(feature.Properties) == 0 || !isJSONObject(feature.Properties) {
		v.add("data.properties must be an object with a content member")
		return
	}
	var properties featurePropertiesIn
	if err := json.Unmarshal(feature.Properties, &properties); err != nil || properties.Content == nil {
		v.add("data.properties.content is required and must be a string")
		return
	}
	content := strings.TrimSpace(*properties.Content)
	switch {
	case content == "":
		v.add("data.properties.content must not be empty")
	case utf8.RuneCountInString(content) > MaxContentRunes:
		v.addf("data.properties.content must have at most %d characters", MaxContentRunes)
	default:
		message.Content = content
	}
}

func validatePoint(v *validator, rawGeometry json.RawMessage, message *ExternalMessage) {
	if len(rawGeometry) == 0 || !isJSONObject(rawGeometry) {
		v.add("data.geometry must be a GeoJSON Point object (RFC 7946 §3.1.2)")
		return
	}

	var point geoJSONPointIn
	if err := json.Unmarshal(rawGeometry, &point); err != nil {
		v.addf("data.geometry is not a valid GeoJSON geometry: %v", err)
		return
	}
	if point.Type == nil || *point.Type != "Point" {
		v.add(`data.geometry.type must be "Point"`)
		return
	}

	var coordinates []float64
	if len(point.Coordinates) == 0 || json.Unmarshal(point.Coordinates, &coordinates) != nil || coordinates == nil {
		v.add("data.geometry.coordinates must be an array of numbers [longitude, latitude]")
		return
	}
	// RFC 7946 §3.1.1: [longitud, latitud] y, opcionalmente, altitud.
	if len(coordinates) < 2 || len(coordinates) > 3 {
		v.addf("data.geometry.coordinates must have 2 or 3 elements [longitude, latitude(, altitude)], got %d", len(coordinates))
		return
	}

	longitude, latitude := coordinates[0], coordinates[1]
	valid := true
	if math.IsNaN(longitude) || longitude < -180 || longitude > 180 {
		v.addf("longitude (coordinates[0]) must be between -180 and 180, got %v", longitude)
		valid = false
	}
	if math.IsNaN(latitude) || latitude < -90 || latitude > 90 {
		v.addf("latitude (coordinates[1]) must be between -90 and 90, got %v", latitude)
		valid = false
	}
	if valid {
		message.Longitude = longitude
		message.Latitude = latitude
	}
}

// validator acumula violaciones para devolverlas todas en una sola respuesta.
type validator struct {
	violations []string
}

func (v *validator) add(violation string) {
	v.violations = append(v.violations, violation)
}

func (v *validator) addf(format string, args ...any) {
	v.add(fmt.Sprintf(format, args...))
}

// requiredString exige un atributo string no vacío.
func (v *validator) requiredString(envelope map[string]json.RawMessage, name string) (string, bool) {
	raw, present := envelope[name]
	if !present || isJSONNull(raw) {
		v.addf("%s is required", name)
		return "", false
	}
	var value string
	if err := json.Unmarshal(raw, &value); err != nil {
		v.addf("%s must be a string", name)
		return "", false
	}
	if value == "" {
		v.addf("%s must be a non-empty string", name)
		return "", false
	}
	return value, true
}

// optionalString valida un atributo opcional: si está presente (y no es
// null) debe ser un string no vacío. Devuelve (valor, presente, válido).
func (v *validator) optionalString(envelope map[string]json.RawMessage, name string) (string, bool, bool) {
	raw, present := envelope[name]
	if !present || isJSONNull(raw) {
		return "", false, false
	}
	var value string
	if err := json.Unmarshal(raw, &value); err != nil {
		v.addf("%s must be a string", name)
		return "", true, false
	}
	if value == "" {
		v.addf("%s must be a non-empty string when present", name)
		return "", true, false
	}
	return value, true, true
}

func firstByte(raw json.RawMessage) byte {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		return 0
	}
	return trimmed[0]
}

func isJSONNull(raw json.RawMessage) bool {
	return string(bytes.TrimSpace(raw)) == "null"
}

func isJSONObject(raw json.RawMessage) bool {
	return firstByte(raw) == '{'
}

func isScalarJSON(raw json.RawMessage) bool {
	switch firstByte(raw) {
	case '{', '[', 0:
		return false
	default:
		return true
	}
}
