<!--
Sección de Completitud Funcional para p4_2F.md — Responsable: Persona 7 (P4).
La numeración final la asigna la Persona 8 al compilar p4_2F.md.
ESTADO: corrida final del 14-dic sobre la topología completa de P4 (Personas 1–7).
Si se integra algún cambio posterior, repetir los tres scripts y agregar una fila.
-->

### Completitud Funcional

GeoPicto mantiene el **100 % de su funcionalidad** en el Prototipo 4. El rediseño para desempeño, confiabilidad e interoperabilidad no elimina ni degrada ningún flujo de usuario. La completitud se certifica de punta a punta, entrando únicamente por el perímetro público (`https://localhost`, `reverse-proxy` → `api-gateway` → microservicios), con tres suites automatizadas que crean usuarios nuevos en cada corrida y recorren los flujos como lo haría la aplicación:

| Suite | Qué certifica |
| --- | --- |
| `scripts/smoke-test.mjs` | Perímetro HTTPS (SPA, panel SSR y assets sin *Mixed Content*), registro, inicio de sesión, renovación y cierre de sesión, publicación, búsqueda y borrado de mensajes, red social por GraphQL, perfiles y avatares (MinIO/WebP), CORS y cookies `HttpOnly; Secure` del panel SSR. |
| `scripts/test-realtime.mjs` | Tickets efímeros y WebSocket `wss://` detrás del proxy, y entrega en vivo de `message.published.v1` (con filtro geográfico), `rating.changed.v1`, `reputation.changed.v1`, `notification.requested.v1` y `message.deleted.v1` a través de RabbitMQ. |
| `scripts/test-interoperability.mjs` | Funcionalidad nueva de P4: exportación GeoJSON e ingesta CloudEvents (ver la sección de Interoperabilidad). |

#### Cobertura por Módulo Funcional

| Módulo | Flujos verificados | Suite |
| --- | --- | --- |
| Autenticación (`auth`) | Registro, registro duplicado `409`, contraseña incorrecta `401`, login por correo, perfil con token, *refresh*, *logout* y *refresh* tras *logout* `401` (Token Revocation). | *smoke* |
| Mensajes (`messages`) | Crear con `X-User-ID` derivado del JWT, sin token `401`, `X-User-ID` falsificado `401`, publicación tras moderación y aparición en `nearby`, solo el autor puede borrar. | *smoke*, *realtime* |
| Moderación (`moderation`) | `message.submitted.v1` → `moderation.completed.v1` → `PUBLISHED` (también para eventos externos). | *smoke*, *interop* |
| Red social (`network`, GraphQL) | Enviar, duplicar (`CONFLICT`), recibir, aceptar y eliminar amistad; consultas múltiples; error `NOT_FOUND`; sin token `401`. | *smoke*, *realtime* |
| Perfiles y avatares (`profile`) | Perfil creado por evento de registro, edición, subida de avatar, `avatarUrl` HTTPS en el origen público, WebP público, resolución en lote, sin token `401`. | *smoke* |
| Calificaciones (`rating`) y reputación (`reputation`) | Voto `LIKE` y eventos en vivo `rating.changed.v1` y `reputation.changed.v1`. | *realtime* |
| Tiempo real (`socket-gateway`) | Ticket de un solo uso, *heartbeat*, `forbidden_topic`, filtro por rango geográfico y `message.deleted.v1`. | *realtime* |
| Presentación (`frontend`, `profile-web`) | SPA y panel SSR por HTTPS, assets `/_next`, redirección sin sesión, login por *Server Action* con cookies seguras. | *smoke* |
| Interoperabilidad (nuevo) | GeoJSON RFC 7946 (`?format` / `Accept`) e ingesta CloudEvents v1.0 con rechazo `400`/`422`. | *interop* |

#### Corridas

| Fecha | Topología | `smoke-test.mjs` | `test-realtime.mjs` | `test-interoperability.mjs` |
| --- | --- | --- | --- | --- |
| 12-dic-2026 | `feat/p4-cache-interop` (Prototipo 3 + Cache-Aside + Interoperabilidad), 25 contenedores | **52/52 OK** | **19/19 OK** (1 prueba informativa omitida: `/internal/publish` no se expone al *host* por S2) | **36/36 OK** |
| 13-dic-2026 | `feat/p4-cache-interop` + `main` (P1 Load Balancer `gateway-1/2` y P4 Service Discovery con Consul), 27 contenedores | **52/52 OK** | **19/19 OK** | **36/36 OK** (p95 de ingesta 51,0 ms) |
| 13-dic-2026 | Lo anterior + `main` con P3 (Replication Pattern: `auth-db` y `messages-db` primario → *Hot Spare*), 29 contenedores | **52/52 OK** | **19/19 OK** | **36/36 OK** (p95 de ingesta 21,0 ms) |
| 14-dic-2026 | **Topología completa de P4**: lo anterior + P5 (clúster activo-activo `gateway`/`auth`/`messages`/`network` ×2 y RabbitMQ ×3 + `rabbitmq-lb`) + P6 (Circuit Breaker), 35 contenedores | **52/52 OK** | **19/19 OK** (tras corregir `rabbitmq-lb`, ver abajo) | **36/36 OK** (p95 de ingesta 29,8 ms) |

La corrida final se ejecutó después de las pruebas destructivas de las demás personas (`test-cluster.sh`, `test-circuit-breaker.mjs`, caída y recuperación de réplicas), con el sistema ya recuperado. En la misma topología pasaron también `test-cache-aside.mjs` (14/14), `test-network-segmentation.sh` (136/136), `test-cluster.sh` (55/55), `test-circuit-breaker.mjs` (13/13) y `test-security-cluster.mjs` (35/35).

#### Hallazgo de la Verificación E2E: Regresión de Notificaciones en el Clúster RabbitMQ

La primera corrida sobre la topología completa falló de forma consistente (3 de 3) en `test-realtime.mjs`: la solicitud de amistad ya no entregaba `notification.requested.v1` por WebSocket.

- **Causa:** `network` publica ese evento mediante la API HTTP de administración de RabbitMQ (`POST http://rabbitmq:15672/api/exchanges/.../publish`), no por AMQP, y descarta los errores en silencio. Con el *Cluster Pattern*, el alias `rabbitmq` pasó a apuntar a `rabbitmq-lb` (HAProxy), que solo reenviaba el puerto AMQP `5672`, así que la conexión al `15672` era rechazada.
- **Corrección:** `scripts/rabbitmq-cluster/haproxy.cfg` agrega el *frontend* `mgmt_front` (`:15672`) balanceado con `roundrobin` y `tcp-check` hacia el `15672` de los tres nodos. El puerto sigue confinado a `broker_net` (`internal: true`) y no se publica al *host*: `test-network-segmentation.sh` pasa 136/136.
- **Lección:** la suite E2E detectó una regresión funcional que las pruebas propias del clúster no cubrían, porque `test-cluster.sh` valida AMQP y no la API HTTP.

Comandos de verificación:

```bash
docker compose up --build -d --wait
node scripts/smoke-test.mjs --insecure
node scripts/test-realtime.mjs --insecure
node scripts/test-interoperability.mjs --insecure
```
