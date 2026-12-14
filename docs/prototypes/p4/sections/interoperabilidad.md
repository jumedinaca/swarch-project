<!--
Sección de Interoperabilidad para p4_2F.md — Responsable: Persona 7 (P4).
La numeración final la asigna la Persona 8 al compilar p4_2F.md.
Contrato completo: docs/interop-contract.md · Prueba: scripts/test-interoperability.mjs
-->

### Interoperabilidad

#### Escenario de Interoperabilidad — Intercambio Geoespacial con Sistemas Externos (*Patrones Adapter / Anti-Corruption Layer y Open-Standard Data Exchange*)

| Parte del Escenario | Especificación |
| --- | --- |
| **Fuente del Estímulo** | Cliente GIS externo (por ejemplo QGIS o un visor MapLibre/Leaflet) o plataforma externa asociada de alertas y eventos geográficos. |
| **Estímulo** | 1) Solicita los mensajes cercanos en un formato geoespacial estándar (**GeoJSON RFC 7946**, con `Accept: application/geo+json` o `?format=geojson`). 2) Envía un evento externo geolocalizado en formato estándar **CloudEvents v1.0 + GeoJSON `Feature`** a `POST /api/interop/events`. |
| **Artefacto** | *Interoperability Adapter* en `services/messages` (`internal/interop/`), la ruta `interop-events` de `api-gateway` detrás de `reverse-proxy` y el contrato formal `docs/interop-contract.md`. |
| **Entorno** | Operación normal a través del perímetro HTTPS (`reverse-proxy` + `api-gateway` con JWT y Rate Limiting). |
| **Respuesta** | **Salida:** traduce las filas internas de `messages` a un `FeatureCollection` RFC 7946 (`Point` con `[longitude, latitude]` y `properties` estandarizadas) sin modificar el esquema PostGIS. **Entrada:** el *Anti-Corruption Layer* valida el sobre CloudEvents v1.0 (`specversion`, `id`, `source`, `type`, `time`) y la geometría GeoJSON, los traduce al modelo canónico de `messages` e inicia el flujo asíncrono normal (`message.submitted.v1` → moderación). |
| **Medida de Respuesta** | El **100 %** de las respuestas de exportación validan contra RFC 7946; el **100 %** de los eventos externos válidos entran a moderación en `< 200 ms`, y el **100 %** de los *payloads* malformados reciben `400`/`422` sin afectar la integridad de `messages-db`. |

#### Patrones Aplicados

**Adapter / Anti-Corruption Layer.** El paquete `services/messages/internal/interop/` es una capa de traducción entre los formatos externos y el modelo de dominio. El dominio, el repositorio PostGIS y los eventos internos no conocen GeoJSON ni CloudEvents, y el adaptador no conoce PostGIS ni RabbitMQ:

| Componente | Responsabilidad |
| --- | --- |
| `interop/geojson.go` | Traduce `domain.Message` → `Feature` / `FeatureCollection` (RFC 7946: orden `[lng, lat]`, sin `crs`, coordenadas a 7 decimales) y negocia el formato (`?format=` gana sobre `Accept`; por defecto se conserva el JSON propietario). |
| `interop/cloudevents.go` | Valida el sobre CloudEvents v1.0 en modo estructurado (atributos requeridos y opcionales, nombres de extensiones `[a-z0-9]`, `data` vs. `data_base64`) y el `Feature` GeoJSON (`Point`, rangos de latitud/longitud, `properties.content`). Acumula **todas** las violaciones y entrega un `ExternalMessage` canónico. |
| `interop/idempotency.go` | Deduplica por `source` + `id` (la identidad de un evento según CloudEvents) en Redis DB 2 durante 24 h, en modo *fail-open*. |
| `handler/interop_handler.go` | Endpoint `POST /interop/events`: aplica `Content-Type`, límite de 64 KiB y validación; reutiliza el caso de uso `CreateMessage` (el mismo de `POST /api/messages`) y responde `202` + `Location`, o errores RFC 9457 (`application/problem+json`). |

**Open-Standard Data Exchange.** GeoPicto se integra mediante tres estándares abiertos: **GeoJSON RFC 7946** (`application/geo+json`) para datos geoespaciales, **CloudEvents v1.0** para el sobre de eventos y **RFC 9457** para los errores. Así, cualquier herramienta GIS o plataforma de eventos que hable estos estándares se integra sin código específico de GeoPicto.

#### Tácticas Aplicadas

| Categoría | Táctica | Materialización en GeoPicto |
| --- | --- | --- |
| Localizar | **Descubrir servicio** (contrato publicado) | `docs/interop-contract.md` documenta los endpoints, los media types, las reglas de validación y los códigos de respuesta. |
| Gestionar interfaces | **Orquestar** | El evento externo se convierte en un `message.submitted.v1` y sigue la coreografía existente: `moderation` → `messages` → `message.published.v1` → `realtime`/`socket-gateway`. |
| Gestionar interfaces | **Adaptar interfaz** | Negociación de contenido JSON ↔ GeoJSON sobre el mismo recurso y traducción CloudEvents → modelo canónico. |
| Resistir ataques (transversal) | **Validar entradas** / **Limitar acceso** | Validación estricta antes de tocar `messages-db`, JWT obligatorio en `api-gateway` y en `messages`, y política `RateLimit=interop-write` (30 de ráfaga y 60/min por usuario). |

#### Decisiones y Compensaciones (*Trade-offs*)

- **El JSON propietario sigue siendo el formato por defecto.** GeoJSON solo se entrega si se pide de forma explícita, así que la SPA, el panel SSR y los escenarios `k6` no cambian. `Vary: Accept` evita que una caché intermedia mezcle formatos.
- **La traducción a GeoJSON ocurre después de Cache-Aside.** Redis DB 2 almacena el modelo interno y un mismo *hit* sirve a ambos formatos, de modo que la interoperabilidad no duplica entradas de caché. El costo es serializar el `FeatureCollection` en cada respuesta, que es despreciable frente a la consulta espacial.
- **Solo se admite el modo estructurado de CloudEvents** (sin modo binario ni *batch*). Simplifica la validación y el contrato, a cambio de que un emisor de modo binario deba adaptar su cliente.
- **La idempotencia es *fail-open*.** Si Redis cae, se prioriza la disponibilidad de la ingesta sobre la deduplicación, en coherencia con Cache-Aside y Rate Limiting. Un reenvío durante esa ventana podría crear un mensaje duplicado.
- **El evento hereda la autoría del JWT.** La cuenta de integración queda como `sender_id`, sin cambiar el esquema; el `source` externo no se persiste.

#### Resultados de la Verificación

Ejecución de `node scripts/test-interoperability.mjs --insecure` sobre la rama `feat/p4-cache-interop` levantada completa con `docker compose up --build` (25 contenedores, entrando por `https://localhost`), el 12 de diciembre de 2026:

| Medida | Resultado | Cumple |
| --- | --- | --- |
| Respuestas GeoJSON válidas contra RFC 7946 | 100 %: celda de prueba por `?format=geojson` y por `Accept`, y los datos reales de Bogotá (200 *features*, radio 5 km). | ✅ |
| Eventos válidos aceptados y en moderación en `< 200 ms` | 5/5 eventos con `202` + `PENDING`: p95 **18,7 ms**, máximo **18,7 ms** (de punta a punta, incluyendo TLS, `reverse-proxy`, `api-gateway`, el INSERT en PostGIS y la publicación en RabbitMQ). El primer evento ya estaba `PUBLISHED` en la primera consulta posterior. | ✅ |
| *Payloads* malformados → `400`/`422` sin afectar `messages-db` | 16/16 rechazados con `400`/`422` + `application/problem+json`; en la celda "canario" de la corrida solo existían los 5 mensajes válidos. | ✅ |
| Controles adicionales | `Content-Type` inválido → `415`; sin JWT → `401` en el *gateway*; reenvío del mismo `source` + `id` → `200 duplicate=true` sin crear mensaje; `?format=kml` → `400`; el JSON propietario sigue siendo el formato por defecto. | ✅ |
| **Total** | **36/36 verificaciones OK** | ✅ |

El 13 de diciembre de 2026 se repitió la corrida tras mezclar `main` (P1 Load Balancer con `gateway-1/2` y P4 Service Discovery con Consul, 27 contenedores, ruta `interop-events` resuelta por `lb://messages`): **36/36 OK**, con p95 de ingesta de **51,0 ms**, dentro del umbral de 200 ms. Tras integrar también P3 (réplicas *Hot Spare* de `auth-db` y `messages-db`, 29 contenedores) el resultado se mantuvo: **36/36 OK**, con p95 de **21,0 ms**. En la corrida final del 14 de diciembre de 2026, sobre la topología completa de P4 (35 contenedores: clúster `messages-1`/`messages-2`, RabbitMQ ×3 y Circuit Breaker), se obtuvo **36/36 OK** con p95 de **29,8 ms**.

**Resiliencia de la ruta de ingesta.** La ruta `interop-events` del *gateway* lleva su propio disyuntor Resilience4j (`interop-events`, misma configuración `default` del Escenario Rel 4). Al detener ambas réplicas de `messages`, el *gateway* respondió `503` con `Retry-After: 10` y `X-Circuit-Breaker: interop-events`. Tras alcanzar el mínimo de llamadas de la ventana, el disyuntor pasó a `OPEN` y respondió en **8–11 ms** (`reason: circuit_open`) en lugar de esperar el *timeout* de 3 s. Así, un emisor externo recibe un rechazo rápido y reintentable, y la caída no se propaga como conexiones colgadas.

Pruebas automatizadas adicionales: `go test ./...` en `services/messages` (más de 30 variantes de eventos inválidos, negociación de contenido, idempotencia, *fail-open* y liberación de la reserva ante fallo) y `mvn test` en `gateway` (56/56 tras mezclar `main`, incluidas las rutas `/api/interop/events` con y sin JWT). `scripts/test-cache-aside.mjs` sigue pasando al 100 %, por lo que el adaptador no interfiere con el escenario P&S 2.
