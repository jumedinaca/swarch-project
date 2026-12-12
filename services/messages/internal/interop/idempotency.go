package interop

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"time"
)

const (
	// IdempotencyTTL es la ventana durante la que se recuerda un evento
	// (source + id) para no crear dos mensajes con el mismo evento.
	IdempotencyTTL = 24 * time.Hour

	// processingMarker reserva la clave mientras el primer intento se procesa.
	processingMarker = "processing"

	idempotencyKeyPrefix = "interop:ce:"
)

// IdempotencyStore es el subconjunto de Redis que usa la deduplicación.
// cache.RedisClient lo implementa (Redis DB 2).
type IdempotencyStore interface {
	SetNX(ctx context.Context, key string, value []byte, ttl time.Duration) (bool, error)
	Get(ctx context.Context, key string) ([]byte, bool, error)
	SetEX(ctx context.Context, key string, value []byte, ttl time.Duration) error
	Del(ctx context.Context, key string) error
}

// IdempotencyKey identifica un CloudEvent: según CloudEvents v1.0, source + id
// es único por evento distinto. Se usa un hash para acotar el tamaño de la clave.
func IdempotencyKey(source, id string) string {
	sum := sha256.Sum256([]byte(source + "\x00" + id))
	return idempotencyKeyPrefix + hex.EncodeToString(sum[:])
}

// IsProcessingMarker indica si el valor guardado es la reserva temporal.
func IsProcessingMarker(value []byte) bool {
	return string(value) == processingMarker
}

// ProcessingMarker devuelve el valor de reserva temporal.
func ProcessingMarker() []byte {
	return []byte(processingMarker)
}
