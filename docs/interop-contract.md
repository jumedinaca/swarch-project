# Contrato de Interoperabilidad de GeoPicto — GeoJSON (RFC 7946) y CloudEvents v1.0

> Prototipo 4 · Escenario de Interoperabilidad · Patrones *Adapter / Anti-Corruption Layer* y *Open-Standard Data Exchange*.
> Implementación: `services/messages/internal/interop/` y `services/messages/internal/handler/interop_handler.go`.
> Prueba de aceptación: `node scripts/test-interoperability.mjs --insecure`.

Este documento es el contrato público que GeoPicto ofrece a sistemas externos (clientes GIS como QGIS o visores MapLibre/Leaflet, y plataformas asociadas de alertas geográficas). Define dos interfaces basadas en estándares abiertos:

| Dirección | Endpoint público | Estándar | Autenticación |
| --- | --- | --- | --- |
| **Salida** (exportación) | `GET /api/messages/nearby` | GeoJSON — [RFC 7946](https://www.rfc-editor.org/rfc/rfc7946) | Pública (igual que hoy) |
| **Entrada** (ingesta) | `POST /api/interop/events` | [CloudEvents v1.0](https://github.com/cloudevents/spec/blob/v1.0.2/cloudevents/spec.md), [formato JSON](https://github.com/cloudevents/spec/blob/v1.0.2/cloudevents/formats/json-format.md), con un GeoJSON `Feature` en `data` | JWT `Bearer` (cuenta de integración) |

Ambas rutas entran por el perímetro existente: `https://<host>` (`reverse-proxy`, TLS 1.2/1.3), luego `api-gateway` (JWT, Rate Limiting) y por último `messages`. El esquema de `messages-db` (PostGIS) **no cambia**: el adaptador solo traduce entre los formatos estándar y el modelo interno.

---

## 1. Salida: mensajes cercanos en GeoJSON (RFC 7946)

### 1.1 Petición

```
GET /api/messages/nearby?lat={lat}&lng={lng}&radius={metros}[&limit={n}][&format=geojson]
Accept: application/geo+json        (alternativa a ?format=geojson)
```

| Parámetro | Obligatorio | Descripción |
| --- | --- | --- |
| `lat`, `lng` | Sí | Centro de la búsqueda en WGS 84 (grados decimales). |
| `radius` | Sí | Radio en metros (`> 0`). |
| `limit` | No | Máximo de mensajes. Por defecto `100` y máximo `200` (paginación de Cache-Aside, P&S Escenario 2). |
| `format` | No | `geojson` fuerza GeoJSON; `json` fuerza el formato propietario. Cualquier otro valor responde `400`. |

**Negociación de contenido**, en este orden:

1. `?format=` gana siempre. Sirve para clientes que no pueden enviar cabeceras, como una capa por URL en QGIS.
2. Sin `?format=`, se responde GeoJSON si `Accept` incluye `application/geo+json` con calidad `q > 0` y esa calidad no es menor que la de los demás tipos de la cabecera.
3. En cualquier otro caso (por ejemplo `Accept: */*` o sin `Accept`) se responde el JSON propietario de siempre. Los clientes actuales (SPA, panel SSR, `k6`) no cambian.

Todas las respuestas de `nearby` incluyen `Vary: Accept` y conservan la cabecera `X-Cache: HIT|MISS|BYPASS` de Cache-Aside. La caché almacena el modelo interno y la traducción a GeoJSON ocurre después, así que un mismo *hit* sirve a ambos formatos. `reverse-proxy` comprime `application/geo+json` con `gzip`.

### 1.2 Respuesta `200 OK` — `Content-Type: application/geo+json`

```json
{
  "type": "FeatureCollection",
  "features": [
    {
      "type": "Feature",
      "id": "6f1c1f0e-1d8e-4a63-9c43-3f9f6b0f6a51",
      "geometry": { "type": "Point", "coordinates": [-74.0834, 4.6371] },
      "properties": {
        "sender_id": "0b4f3b9e-77a4-4a7e-8d0e-2a8d2c5f1e10",
        "content": "Cierre vial en la calle 26",
        "status": "PUBLISHED",
        "moderation_status": "ALLOW",
        "version": 2,
        "created_at": "2026-12-12T15:04:05.123456Z",
        "updated_at": "2026-12-12T15:04:06.001Z"
      }
    }
  ]
}
```

Reglas de traducción (modelo interno → RFC 7946):

| Modelo interno (`messages`) | GeoJSON | Regla RFC 7946 |
| --- | --- | --- |
| `id` (UUID) | `Feature.id` (string) | §3.2: identificador string o número. |
| `location` (`GEOGRAPHY(Point, 4326)`) | `geometry: {"type":"Point","coordinates":[longitude, latitude]}` | §3.1.1–3.1.2: orden **[longitud, latitud]**, WGS 84, redondeado a 7 decimales (~1 cm, §11.2). |
| `sender_id`, `content`, `status`, `moderation_status`, `version`, `created_at`, `updated_at` | `properties.*` (mismos nombres que la API JSON) | §3.2: `properties` es un objeto. Las fechas van en RFC 3339 UTC. |
| — | Sin miembro `crs` | §4: RFC 7946 eliminó `crs`; el CRS es siempre WGS 84. |

Solo se exportan mensajes `PUBLISHED`, igual que en el formato JSON. Si no hay resultados, la respuesta es `{"type":"FeatureCollection","features":[]}` y nunca `null`.

### 1.3 Errores

| Código | Causa |
| --- | --- |
| `400` | `lat`/`lng`/`radius` faltantes o inválidos, `limit` no positivo o `format` no soportado. |
| `429` | Rate Limiting del *gateway* (política `nearby`, por IP). |

---

## 2. Entrada: eventos externos CloudEvents v1.0 + GeoJSON `Feature`

### 2.1 Petición (modo estructurado)

```
POST /api/interop/events
Authorization: Bearer <JWT de la cuenta de integración>
Content-Type: application/cloudevents+json        (también se acepta application/json)
```

```json
{
  "specversion": "1.0",
  "id": "alert-2026-12-12-000123",
  "source": "urn:partner:alertas-bogota",
  "type": "co.geopicto.interop.message.v1",
  "time": "2026-12-12T15:04:05Z",
  "datacontenttype": "application/geo+json",
  "subject": "road-closure",
  "partnerref": "ABC-123",
  "data": {
    "type": "Feature",
    "geometry": { "type": "Point", "coordinates": [-74.0834, 4.6371] },
    "properties": { "content": "Cierre vial en la calle 26" }
  }
}
```

La cuenta de integración es un usuario normal de GeoPicto: se registra en `POST /api/auth/register`, obtiene su JWT con `POST /api/auth/login` y queda como autor (`sender_id`) de los mensajes que ingiera. Solo se admite el **modo estructurado**. El modo binario (`ce-*` en cabeceras) y el modo *batch* (`application/cloudevents-batch+json`) no se admiten.

### 2.2 Validación del sobre CloudEvents v1.0

| Atributo | Regla |
| --- | --- |
| `specversion` | **Obligatorio**. String exactamente `"1.0"`. |
| `id` | **Obligatorio**. String no vacío. Junto con `source` identifica el evento (§2.4). |
| `source` | **Obligatorio**. String no vacío con formato URI-reference (por ejemplo `urn:partner:x` o `https://partner.example/alerts`). |
| `type` | **Obligatorio**. Debe ser `co.geopicto.interop.message.v1`; cualquier otro tipo se rechaza. |
| `time` | **Obligatorio en este contrato** (opcional en la especificación). Timestamp RFC 3339. |
| `datacontenttype` | Opcional. Si está presente debe ser `application/geo+json` o `application/json`. |
| `dataschema` | Opcional. Si está presente debe ser un URI absoluto. |
| `subject` | Opcional. Si está presente debe ser un string no vacío. |
| Extensiones | Opcionales. Nombres solo con `a-z` y `0-9`, y valores escalares (string, número, booleano o `null`). Se aceptan pero no se almacenan. |
| `data` | **Obligatorio**. Un GeoJSON `Feature` en JSON. `data_base64` se rechaza. |

### 2.3 Validación de `data` (GeoJSON RFC 7946)

| Miembro | Regla |
| --- | --- |
| `data.type` | `"Feature"`. |
| `data.geometry` | Objeto `{"type":"Point","coordinates":[longitude, latitude]}`, con altitud opcional como tercer elemento (se descarta). No se admiten otras geometrías. |
| Longitud / latitud | Números en `[-180, 180]` y `[-90, 90]`. Unas coordenadas invertidas (`[lat, lng]`) solo se detectan si quedan fuera de rango: el emisor es responsable de respetar el orden `[longitud, latitud]` de RFC 7946. |
| `data.properties.content` | String obligatorio, no vacío tras recortar espacios, de máximo 1000 caracteres. |
| Tamaño total | Máximo 64 KiB por evento. |

### 2.4 Anti-Corruption Layer: traducción y flujo

1. El adaptador valida el sobre y la geometría **antes** de tocar la base de datos y reporta **todas** las violaciones encontradas, no solo la primera.
2. Traduce el evento al modelo canónico: `content ← data.properties.content`, `location ← (coordinates[1], coordinates[0])` y `sender_id ← sub` del JWT. Los atributos externos (`source`, `id`, `subject`, extensiones) no se filtran al dominio.
3. Crea el mensaje en estado `PENDING` con el mismo caso de uso que `POST /api/messages`. Ese caso de uso publica `message.submitted.v1` en RabbitMQ y el mensaje sigue el flujo normal de moderación (`moderation.completed.v1` → `PUBLISHED`/`BLOCKED`), invalidación de Cache-Aside y `message.published.v1`.
4. **Idempotencia**: según CloudEvents, `source` + `id` identifica un evento. El adaptador lo registra durante 24 h en Redis DB 2 (`interop:ce:<sha256(source, id)>`, la misma conexión de Cache-Aside, por lo que requiere `CACHE_ENABLED=true`), de modo que un reenvío no crea un segundo mensaje. Si Redis no responde, el evento se procesa igualmente sin deduplicar (*fail-open*, igual que Cache-Aside).

### 2.5 Respuestas

**`202 Accepted`**: el evento es válido, el mensaje se creó y entró a moderación. La cabecera `Location: /api/messages/{messageId}` permite consultar su estado con el mismo JWT.

```json
{
  "messageId": "6f1c1f0e-1d8e-4a63-9c43-3f9f6b0f6a51",
  "status": "PENDING",
  "moderationStatus": "PENDING",
  "eventId": "alert-2026-12-12-000123",
  "eventSource": "urn:partner:alertas-bogota",
  "eventType": "co.geopicto.interop.message.v1",
  "duplicate": false
}
```

**`200 OK`**: el mismo `source` + `id` ya se había recibido. No se crea nada y se devuelve el `messageId` original con `"status": "DUPLICATE"` y `"duplicate": true`.

**Errores** en formato `application/problem+json` (RFC 9457):

```json
{
  "type": "about:blank",
  "title": "Unprocessable Entity",
  "status": 422,
  "detail": "the event does not satisfy CloudEvents v1.0 / GeoJSON RFC 7946",
  "violations": [
    "specversion must be \"1.0\", got \"0.3\"",
    "latitude (coordinates[1]) must be between -90 and 90, got 95"
  ]
}
```

| Código | Causa | ¿Toca `messages-db`? |
| --- | --- | --- |
| `400` | El cuerpo está vacío, no es JSON válido, no es un único objeto (por ejemplo un arreglo *batch*) o no es UTF-8. | No |
| `401` | Falta el JWT o es inválido, está expirado o fue revocado (lo rechaza el *gateway*). | No |
| `409` | Un evento con el mismo `source` + `id` aún se está procesando. Incluye `Retry-After: 1`. | No |
| `413` | El evento supera 64 KiB. | No |
| `415` | `Content-Type` distinto de `application/cloudevents+json` o `application/json`. | No |
| `422` | JSON bien formado que viola CloudEvents v1.0 o RFC 7946 (§2.2–2.3). | No |
| `429` | Rate Limiting del *gateway* (política `interop-write`: 30 eventos de ráfaga y 60/min por usuario). | No |
| `500` | Fallo al persistir. Se libera la reserva de idempotencia y el emisor puede reintentar con el mismo `id`. | No (la transacción falla) |

---

## 3. Medida de respuesta del escenario y cómo se verifica

| Medida (plan P4) | Verificación en `scripts/test-interoperability.mjs` |
| --- | --- |
| El 100 % de las respuestas de exportación validan contra RFC 7946. | Valida con un validador RFC 7946 el `FeatureCollection` de la celda de prueba (por `?format=geojson` y por `Accept`) y el de los datos reales de Bogotá (radio 5 km, hasta 200 *features*). |
| El 100 % de los eventos externos válidos entran a moderación en `< 200 ms`. | Envía N eventos válidos (5 por defecto), exige `202` + `PENDING` en `< 200 ms` cada uno y comprueba que el primero sale de moderación como `PUBLISHED`. |
| El 100 % de los payloads malformados reciben `400`/`422` sin afectar `messages-db`. | Envía 16 payloads inválidos y exige `400`/`422` + `problem+json`. Luego comprueba que en la celda "canario" de la corrida solo existen los N mensajes válidos. |

Las pruebas unitarias (`go test ./internal/interop/ ./internal/handler/`) cubren más de 30 variantes de eventos inválidos, la negociación de contenido, la idempotencia y el *fail-open*. Las pruebas del *gateway* (`GatewayRoutingTests`) cubren el enrutamiento de `/api/interop/events` con y sin JWT.

## 4. Ejemplos rápidos

```bash
# Exportar a GeoJSON (y abrirlo en QGIS como capa vectorial desde URL)
curl -k "https://localhost/api/messages/nearby?lat=4.6371&lng=-74.0834&radius=2000&format=geojson"

# Ingerir un evento externo
TOKEN=$(curl -sk https://localhost/api/auth/login -H 'Content-Type: application/json' \
  -d '{"usernameOrEmail":"partner","password":"..."}' | jq -r .data.token)
curl -k https://localhost/api/interop/events \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/cloudevents+json' \
  -d '{"specversion":"1.0","id":"evt-1","source":"urn:partner:demo","type":"co.geopicto.interop.message.v1",
       "time":"2026-12-12T15:04:05Z","data":{"type":"Feature",
       "geometry":{"type":"Point","coordinates":[-74.0834,4.6371]},"properties":{"content":"Hola desde un sistema externo"}}}'
```
