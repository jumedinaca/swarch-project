<!--
Sección de Confiabilidad — Escenario Rel 4 (Circuit Breaker) para p4_2F.md.
Responsable: Persona 6 (P4). La numeración final la asigna quien compila p4_2F.md.
Evidencia generada con:
    NODE_EXTRA_CA_CERTS=nginx/certs/ca.pem node scripts/test-circuit-breaker.mjs --json docs/prototypes/p4/evidencia/rel4-circuit-breaker.json
-->

##### Escenario Rel 4 — Contención de Fallos en Cascada (*Circuit Breaker Pattern*, definido por el equipo)

| Parte del Escenario | Especificación |
| --- | --- |
| **Fuente del Estímulo** | Un microservicio aguas abajo del API Gateway (p. ej. `reputation`, `rating`, `network`, `profile` o `messages`). |
| **Estímulo** | El servicio se cuelga (acepta conexiones pero no responde), se cae o responde `502/503/504` de forma sostenida. |
| **Artefacto** | `api-gateway` (`gateway-1`, `gateway-2`) y las rutas que enruta hacia ese servicio. |
| **Entorno** | Operación normal a través del perímetro HTTPS, con usuarios concurrentes usando también otras rutas. |
| **Respuesta** | El *gateway* corta cada llamada colgada con un *TimeLimiter* y responde un *fallback* `503` + `Retry-After` con `degraded: true`. Con ≥ 50 % de fallos o llamadas lentas en la ventana, el disyuntor de ese servicio se **abre**: deja de llamarlo y responde el *fallback* al instante. Pasados 10 s prueba con 3 llamadas (**HALF_OPEN**) y, si van bien, se **cierra** solo. Las demás rutas siguen respondiendo con normalidad. |
| **Medida de Respuesta** | Ninguna petición espera más que el *TimeLimiter* (3 s) en lugar de los 60 s del proxy; con el disyuntor abierto el *gateway* responde sin llamar al servicio en **p95 < 50 ms** (medido: p50 10 ms / p95 13 ms, de los que ~7 ms son la consulta de la lista negra de S5 en Redis; el disyuntor y el *fallback* agregan pocos ms sobre el piso de 3 ms del *gateway*); **0** errores en las rutas de otros servicios; recuperación automática **OPEN → HALF_OPEN → CLOSED** sin intervención en ≤ 1 min tras restaurar el servicio (medido: < 10 s). |

**Problema arquitectónico.** `api-gateway` es el único componente que hace llamadas síncronas a los microservicios. Antes de P4, si uno de ellos se colgaba, cada petición quedaba retenida en el *gateway* hasta el `proxy_read_timeout` de 60 s de Nginx. Las conexiones y la memoria del *gateway* se iban agotando y el fallo de un servicio auxiliar (p. ej. la reputación) degradaba rutas sanas como el mapa o el inicio de sesión: un **fallo en cascada**.

###### Tácticas de Disponibilidad Aplicadas

| Categoría (Bass, Clements y Kazman) | Táctica | Cómo se aplica |
| --- | --- | --- |
| Detectar fallos | *Timeout* | `TimeLimiter` de 3 s por llamada (15 s en `profiles` por la subida de avatares). |
| Detectar fallos | Monitoreo de condición | Ventana deslizante de las últimas 10 llamadas por disyuntor: tasa de fallos y de llamadas lentas (> 2 s). |
| Recuperarse de fallos (preparación y reparación) | Degradación | El *fallback* responde `503` con `degraded: true`, `Retry-After` y un mensaje para el usuario; los frontends conservan lo que ya mostraban. |
| Recuperarse de fallos (reintroducción) | Reintroducción controlada | Estado `HALF_OPEN`: solo 3 llamadas de prueba antes de volver a confiar en el servicio. |
| Prevenir fallos | Retiro de servicio | Con el disyuntor abierto, el servicio deja de recibir tráfico y puede recuperarse sin carga. |

###### Patrón — *Circuit Breaker* con *Fallback* y *Timeout* (Escenario Rel 4)

- **Por qué este patrón y no otro.** Los servicios de GeoPicto no se llaman entre sí de forma síncrona, así que el único punto donde un fallo puede propagarse en cadena es `api-gateway`. Por eso el disyuntor va ahí, y no como *sidecar* en cada servicio (*Service Mesh*, descartado en P&S 2). Un *Retry* por sí solo empeoraría el problema: multiplica la carga sobre un servicio que ya está fallando.
- **Diseño e implementación** (`gateway/`):
  - Dependencia `spring-cloud-starter-circuitbreaker-reactor-resilience4j` (Resilience4j 2.3 reactivo) y filtro `CircuitBreaker` de Spring Cloud Gateway en `application.yml`.
  - **Un disyuntor por servicio**, con su propio estado. Así la caída de `reputation` no abre el de `messages-nearby`:

| Disyuntor | Rutas (`application.yml`) | *TimeLimiter* |
| --- | --- | --- |
| `messages-nearby` | `GET /api/messages/nearby` | 3 s |
| `messages-create` | `POST /api/messages` | 3 s |
| `network-graphql` | `/api/network/graphql` | 3 s |
| `profiles` | `/api/profiles/**` (protegidas) | 15 s |
| `rating` | `/api/ratings/**` (`rating-write` y `rating-service`) | 3 s |
| `reputation` | `/api/reputation/**` | 3 s |

  - **Umbrales** (`resilience4j.circuitbreaker.configs.default`): ventana `COUNT_BASED` de `10` llamadas con mínimo `5`; `failureRateThreshold: 50`; `slowCallDurationThreshold: 2s` con `slowCallRateThreshold: 50`; `waitDurationInOpenState: 10s`; `permittedNumberOfCallsInHalfOpenState: 3`; transición automática `OPEN → HALF_OPEN`. Cuentan como fallo las excepciones (conexión rechazada, sin instancias en Consul), los *timeouts* y las respuestas `502`, `503` y `504` (`statusCodes`).
  - **Orden de filtros.** `CircuitBreaker` es el **último** filtro de cada ruta, así que solo envuelve la llamada al servicio. Un `401` de `JwtAuth` o un `429` de `RateLimit` no cuentan como fallo del servicio: un ataque de fuerza bruta no puede abrir el disyuntor de una ruta sana.
  - **`FallbackController`** (WebFlux, `forward:/fallback/<disyuntor>`). Arma la respuesta en memoria, sin E/S: `503 Service Unavailable`, `Retry-After: 10`, `X-Circuit-Breaker` y `X-Circuit-Breaker-State`, y un JSON con `degraded: true`, el estado del disyuntor y la causa (`circuit_open`, `timeout`, `upstream_error` o `unavailable`). No inventa datos (p. ej. una lista vacía de notas): los frontends tratan el `503` como error, muestran el `message` y conservan lo que ya estaba en pantalla. Las escrituras no se aplican y el cliente puede reintentar.
  - **Interacción con el resto de P4.** Nginx solo reintenta en otra réplica ante `502` (`proxy_next_upstream error timeout http_502`), así que el `503` del *fallback* no se duplica entre `gateway-1` y `gateway-2`. El estado de cada disyuntor es local a su réplica; ambas lo abren al ver los mismos fallos. El *health indicator* de los disyuntores está desactivado: un servicio caído no debe marcar `unhealthy` al *gateway* (Docker lo reiniciaría y Nginx lo sacaría del *pool*).
  - **Observabilidad.** `/actuator/circuitbreakers` expone el estado de cada disyuntor dentro del contenedor; no se publica en el perímetro (Escenario S2).
- **Pruebas automatizadas.** `CircuitBreakerTests.java` (9 casos, parte de `mvn test` en CI) levanta el *gateway* contra servicios simulados y verifica:
  - que los umbrales de `application.yml` se aplican;
  - la apertura tras los fallos y el fallo rápido sin llamar al servicio;
  - el corte por *TimeLimiter* de un servicio lento y que un `503` aguas abajo cuenta como fallo;
  - la recuperación por `HALF_OPEN`;
  - el aislamiento entre rutas;
  - que los `401` de `JwtAuth` no cuentan para el disyuntor.
- **Compensaciones (*trade-offs*).**
  - Una llamada lenta pero válida (> 3 s) se corta y recibe `503`. En una escritura cortada a mitad, el servicio podría completarla aunque el cliente vea el error; el cliente debe reintentar de forma idempotente.
  - Mientras el disyuntor está abierto (10 s), incluso peticiones que habrían funcionado reciben el *fallback*.
  - En pruebas de estrés, si más del 50 % de las llamadas a `nearby` superan 2 s, el disyuntor se abre y el sistema descarta carga con `503` rápidos en vez de acumular latencia (comportamiento esperado al leer la rodilla de rendimiento).
- **Evidencia de verificación** (`NODE_EXTRA_CA_CERTS=nginx/certs/ca.pem node scripts/test-circuit-breaker.mjs`):

Servicio colgado (`docker compose pause reputation`):

```text
Circuit Breaker — servicio: reputation (pause), disyuntor: reputation, gateway: https://localhost
0. Linea base
OK   registro de usuario de prueba
OK   /api/reputation/me responde sin el disyuntor de por medio
OK   disyuntores CLOSED en las dos replicas (gateway-1=CLOSED gateway-2=CLOSED)
1. Falla: docker compose pause reputation
INFO lote 1: 503 503 503 503 503 503 503 503 503 503 | gateway-1=OPEN gateway-2=OPEN
2. CLOSED -> OPEN
OK   toda peticion fallida recibe el fallback 503 con degraded: true
OK   el fallback incluye Retry-After
OK   ninguna peticion queda colgada: la mas lenta tardo 2822.5 ms (TimeLimiter 3000 ms, sin disyuntor hasta 60 s)
OK   el disyuntor se abre en las dos replicas (gateway-1=OPEN gateway-2=OPEN)
INFO causas reportadas por el fallback: {"timeout":10}
3. OPEN: fallo rapido y sin cascada
OK   con el disyuntor abierto todas responden 503 por circuit_open
OK   fallo rapido en el gateway: p50 10.0 ms, p95 13.0 ms (< 50 ms, urt= de Nginx)
INFO tiempo total visto por el cliente (TLS + proxy + gateway): p50 11.1 ms, p95 14.6 ms
INFO piso del gateway sin Redis ni disyuntor (401 sin token): p50 3.0 ms, p95 4.0 ms
INFO replicas del gateway que respondieron el fallo rapido: 2
OK   otra ruta (GET /api/messages/nearby) sigue sana: 200 en 34.5 ms
OK   otra ruta protegida (GET /api/profiles/me) sigue sana: 200 en 21.1 ms
4. Recuperacion: docker compose unpause reputation
INFO gateway-1: OPEN -> HALF_OPEN -> CLOSED
INFO gateway-2: OPEN -> HALF_OPEN -> CLOSED
OK   el servicio vuelve a responder y los disyuntores se cierran solos en 9.8 s
OK   las replicas pasaron por HALF_OPEN antes de cerrarse
Circuit Breaker verificado: CLOSED -> OPEN -> HALF_OPEN -> CLOSED.
```

Servicio caído (`--fault stop`):

```text
Circuit Breaker — servicio: reputation (stop), disyuntor: reputation, gateway: https://localhost
0. Linea base
OK   registro de usuario de prueba
OK   /api/reputation/me responde sin el disyuntor de por medio
OK   disyuntores CLOSED en las dos replicas (gateway-1=CLOSED gateway-2=CLOSED)
1. Falla: docker compose stop reputation
INFO lote 1: 503 503 503 503 503 503 503 503 503 503 | gateway-1=OPEN gateway-2=OPEN
2. CLOSED -> OPEN
OK   toda peticion fallida recibe el fallback 503 con degraded: true
OK   el fallback incluye Retry-After
OK   ninguna peticion queda colgada: la mas lenta tardo 1930.3 ms (TimeLimiter 3000 ms, sin disyuntor hasta 60 s)
OK   el disyuntor se abre en las dos replicas (gateway-1=OPEN gateway-2=OPEN)
INFO causas reportadas por el fallback: {"unavailable":10}
3. OPEN: fallo rapido y sin cascada
OK   con el disyuntor abierto todas responden 503 por circuit_open
OK   fallo rapido en el gateway: p50 7.0 ms, p95 17.0 ms (< 50 ms, urt= de Nginx)
INFO tiempo total visto por el cliente (TLS + proxy + gateway): p50 8.6 ms, p95 18.8 ms
INFO piso del gateway sin Redis ni disyuntor (401 sin token): p50 3.0 ms, p95 4.0 ms
INFO replicas del gateway que respondieron el fallo rapido: 2
OK   otra ruta (GET /api/messages/nearby) sigue sana: 200 en 23.6 ms
OK   otra ruta protegida (GET /api/profiles/me) sigue sana: 200 en 39.3 ms
4. Recuperacion: docker compose start reputation
INFO gateway-1: OPEN -> HALF_OPEN -> CLOSED
INFO gateway-2: OPEN -> HALF_OPEN -> CLOSED
OK   el servicio vuelve a responder y los disyuntores se cierran solos en 7.6 s
OK   las replicas pasaron por HALF_OPEN antes de cerrarse
Circuit Breaker verificado: CLOSED -> OPEN -> HALF_OPEN -> CLOSED.
```

| Medida | Servicio colgado (`pause`) | Servicio caído (`stop`) | Sin disyuntor (antes de P4) |
| --- | --- | --- | --- |
| Petición más lenta durante la falla | 2.8 s (*TimeLimiter*) | 1.9 s | hasta 60 s (`proxy_read_timeout`) |
| Tiempo del *gateway* con el disyuntor abierto (p50 / p95) | 10 / 13 ms | 7 / 17 ms | — (cada petición espera al servicio) |
| Rutas de otros servicios durante la falla | 200 | 200 | cada petición al servicio colgado retiene una conexión del *gateway* hasta 60 s (riesgo de cascada; no medido aquí) |
| Recuperación automática | 9.8 s (OPEN → HALF_OPEN → CLOSED) | 7.6 s | — |

Los reportes completos quedan en `docs/prototypes/p4/evidencia/rel4-circuit-breaker.json` y `rel4-circuit-breaker-stop.json`.
