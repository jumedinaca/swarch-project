package cache

import (
	"context"
	"encoding/json"
	"fmt"
	"math"
	"strings"
	"time"

	"messages/internal/domain"
)

const (
	// StatusHit indica que la consulta se resolvió directamente desde Redis DB 2.
	StatusHit = "HIT"
	// StatusMiss indica que la consulta fue a PostGIS y se almacenó en Redis DB 2.
	StatusMiss = "MISS"
	// StatusBypass indica que la caché estaba deshabilitada o Redis no respondió (fail-open).
	StatusBypass = "BYPASS"

	// tileSizeDeg (~2.78 km) define la super-celda de versionado espacial O(1).
	// Para cualquier radio <= 2000 m, el bounding box intersecta entre 1 y 4 celdas.
	tileSizeDeg = 0.025

	// maxTileRadiusMeters acota el uso de super-celdas; radios mayores usan la época global.
	maxTileRadiusMeters = 5000.0

	globalVersionKey = "geo:globalver"
	tileVersionTTL   = 2 * time.Hour
)

// Store abstrae las operaciones mínimas de Redis para facilitar pruebas unitarias.
type Store interface {
	Ping(ctx context.Context) error
	Get(ctx context.Context, key string) ([]byte, bool, error)
	MGet(ctx context.Context, keys ...string) ([]string, error)
	SetEX(ctx context.Context, key string, value []byte, ttl time.Duration) error
	IncrWithTTL(ctx context.Context, key string, ttl time.Duration) (int64, error)
}

// NearbyCache implementa el patrón Cache-Aside sobre Redis DB 2 para GET /messages/nearby.
type NearbyCache struct {
	store Store
	ttl   time.Duration
}

// NewNearbyCache crea un gestor Cache-Aside con TTL acotado (por defecto 20 s).
func NewNearbyCache(store Store, ttl time.Duration) *NearbyCache {
	if ttl <= 0 {
		ttl = 20 * time.Second
	}
	return &NearbyCache{
		store: store,
		ttl:   ttl,
	}
}

// Ping comprueba disponibilidad de la tienda de caché (para /health).
func (c *NearbyCache) Ping(ctx context.Context) error {
	return c.store.Ping(ctx)
}

// GridStepForRadius devuelve el paso de cuantización en grados adaptado al radio:
// radios muy pequeños conservan precisión (~5.5 m) y radios grandes agrupan hotspots (~111–222 m).
func GridStepForRadius(radiusMeters float64) (step float64, decimals int) {
	switch {
	case radiusMeters < 50:
		return 0.00005, 5
	case radiusMeters <= 250:
		return 0.0005, 4
	case radiusMeters < 1000:
		return 0.001, 3
	default:
		return 0.002, 3
	}
}

// QuantizeCoord redondea una coordenada a la celda espacial más cercana.
func QuantizeCoord(val, step float64, decimals int) string {
	snapped := math.Round(val/step) * step
	if snapped == 0 {
		snapped = 0 // evita "-0.000"
	}
	return fmt.Sprintf("%.*f", decimals, snapped)
}

// TileKeysForQuery devuelve las claves de versión espacial que cubren el círculo (lat, lng, radius).
func TileKeysForQuery(lat, lng, radiusMeters float64) []string {
	if radiusMeters > maxTileRadiusMeters {
		return []string{globalVersionKey}
	}

	dLat := radiusMeters / 111320.0
	cosLat := math.Cos(lat * math.Pi / 180.0)
	if cosLat < 0.01 {
		cosLat = 0.01
	}
	dLng := radiusMeters / (111320.0 * cosLat)

	minLatIdx := int(math.Floor((lat - dLat) / tileSizeDeg))
	maxLatIdx := int(math.Floor((lat + dLat) / tileSizeDeg))
	minLngIdx := int(math.Floor((lng - dLng) / tileSizeDeg))
	maxLngIdx := int(math.Floor((lng + dLng) / tileSizeDeg))

	// Seguridad adicional: si la consulta cubre demasiadas super-celdas, usar época global.
	if (maxLatIdx-minLatIdx+1)*(maxLngIdx-minLngIdx+1) > 9 {
		return []string{globalVersionKey}
	}

	keys := make([]string, 0, (maxLatIdx-minLatIdx+1)*(maxLngIdx-minLngIdx+1))
	for latIdx := minLatIdx; latIdx <= maxLatIdx; latIdx++ {
		for lngIdx := minLngIdx; lngIdx <= maxLngIdx; lngIdx++ {
			keys = append(keys, fmt.Sprintf("geo:tilever:%d:%d", latIdx, lngIdx))
		}
	}
	return keys
}

// TileKeyForPoint devuelve la clave de versión espacial correspondiente a un mensaje puntual.
func TileKeyForPoint(lat, lng float64) string {
	latIdx := int(math.Floor(lat / tileSizeDeg))
	lngIdx := int(math.Floor(lng / tileSizeDeg))
	return fmt.Sprintf("geo:tilever:%d:%d", latIdx, lngIdx)
}

// BuildCacheKey construye la clave completa de caché:
// geo:nearby:<ver>:<lat_grid>:<lng_grid>:<radius>:<limit>
func (c *NearbyCache) BuildCacheKey(ctx context.Context, lat, lng, radius float64, limit int32) (string, error) {
	versionKeys := TileKeysForQuery(lat, lng, radius)
	versions, err := c.store.MGet(ctx, versionKeys...)
	if err != nil {
		return "", err
	}

	var verBuilder strings.Builder
	for i, v := range versions {
		if i > 0 {
			verBuilder.WriteByte('.')
		}
		if v == "" {
			verBuilder.WriteByte('0')
		} else {
			verBuilder.WriteString(v)
		}
	}

	step, decimals := GridStepForRadius(radius)
	latGrid := QuantizeCoord(lat, step, decimals)
	lngGrid := QuantizeCoord(lng, step, decimals)
	radiusBucket := int64(math.Round(radius))

	return fmt.Sprintf(
		"geo:nearby:%s:%s:%s:%d:%d",
		verBuilder.String(),
		latGrid,
		lngGrid,
		radiusBucket,
		limit,
	), nil
}

// Get consulta la caché por la clave cuantizada y versionada.
// Devuelve (messages, StatusHit, nil) en hit, (nil, StatusMiss, nil) en miss,
// o (nil, StatusBypass, err) ante fallo de Redis.
func (c *NearbyCache) Get(
	ctx context.Context,
	lat, lng, radius float64,
	limit int32,
) ([]*domain.Message, string, error) {
	key, err := c.BuildCacheKey(ctx, lat, lng, radius, limit)
	if err != nil {
		return nil, StatusBypass, err
	}

	raw, found, err := c.store.Get(ctx, key)
	if err != nil {
		return nil, StatusBypass, err
	}
	if !found {
		return nil, StatusMiss, nil
	}

	var messages []*domain.Message
	if err := json.Unmarshal(raw, &messages); err != nil {
		return nil, StatusMiss, err
	}
	if messages == nil {
		messages = []*domain.Message{}
	}
	return messages, StatusHit, nil
}

// Set almacena la respuesta canónica en Redis DB 2 con el TTL configurado.
func (c *NearbyCache) Set(
	ctx context.Context,
	lat, lng, radius float64,
	limit int32,
	messages []*domain.Message,
) error {
	key, err := c.BuildCacheKey(ctx, lat, lng, radius, limit)
	if err != nil {
		return err
	}

	if messages == nil {
		messages = []*domain.Message{}
	}
	payload, err := json.Marshal(messages)
	if err != nil {
		return err
	}
	return c.store.SetEX(ctx, key, payload, c.ttl)
}

// InvalidateAt invalida en O(1) las consultas cercanas a (lat, lng) incrementando
// la versión de su super-celda y de la época global (para radios > 5 km).
func (c *NearbyCache) InvalidateAt(ctx context.Context, lat, lng float64) error {
	tileKey := TileKeyForPoint(lat, lng)
	_, errTile := c.store.IncrWithTTL(ctx, tileKey, tileVersionTTL)
	_, errGlobal := c.store.IncrWithTTL(ctx, globalVersionKey, tileVersionTTL)
	if errTile != nil {
		return errTile
	}
	return errGlobal
}
