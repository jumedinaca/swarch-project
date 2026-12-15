# Guion de Presentación Final — GeoPicto (13 minutos exactos)

**Equipo:** 2F · **Curso:** Arquitectura de Software (2026-II, UNAL)  
**Diapositivas:** [`slides-p4.html`](./slides-p4.html) (abrir en navegador; tecla `N` para notas, `T` para cronómetro de 13 min, `F` para pantalla completa, clic en los diagramas para zoom).

> **Ritmo calibrado:** ~135 palabras por minuto (hablando natural, sin correr). Cada bloque incluye el **guion hablado**, **3 ideas ancla para memorizar** (sin depender de leer) y el **tiempo exacto**.

---

## Mapa de Tiempos (13:00 totales)

| Bloque                                            | Diapos  | Duración  | Marca de reloj |
| :------------------------------------------------ | :-----: | :-------: | :------------: |
| 1. Introducción al proyecto                       |  1 – 2  | **1 min** | `0:00 → 1:00`  |
| 2. Seguridad (C&C + Despliegue)                   |  3 – 4  | **2 min** | `1:00 → 3:00`  |
| 3. Rendimiento y Escalabilidad (C&C + Despliegue) |  5 – 6  | **2 min** | `3:00 → 5:00`  |
| 4. Confiabilidad (C&C + Despliegue)               |  7 – 8  | **2 min** | `5:00 → 7:00`  |
| 5. Interoperabilidad (C&C)                        |    9    | **1 min** | `7:00 → 8:00`  |
| 6. Demostración en vivo (P&S + Confiabilidad)     | 10 – 12 | **5 min** | `8:00 → 13:00` |

---

## Bloque 1 — Introducción al proyecto (1 min · `0:00 – 1:00`)

### Slide 1 → Slide 2

**Guion (~135 palabras):**

> Buenos días. Somos el Equipo 2F y presentamos **GeoPicto**, una red social donde los usuarios publican, descubren y califican mensajes anclados a coordenadas GPS reales, con perfiles, red de amigos, moderación automática, reputación y notificaciones en tiempo real.
>
> _(Pasar a Slide 2)_  
> El sistema corre sobre una arquitectura de microservicios: dos frontends —una app en Expo y un panel SSR en Next.js—, un proxy inverso, un API Gateway y **9 microservicios** en Go, Python y Elixir, cada uno dueño exclusivo de su base de datos y sin llamadas síncronas entre sí, coreografiados mediante un broker.
>
> Evolucionamos en tres etapas: en el Prototipo 2 logramos completitud funcional; en el 3 blindamos **Seguridad** y medimos la línea base de rendimiento; y en este Prototipo 4 escalamos a **35 contenedores** y **12 redes** integrando **Rendimiento, Confiabilidad e Interoperabilidad**, manteniendo el **100 %** de los flujos funcionales verificados.

**3 ideas ancla para recordar:**

1. Qué es: red social geoespacial (PostGIS + GraphQL + WS en tiempo real).
2. Forma: 2 frontends + Nginx + Gateway + 9 microservicios políglotas desacoplados por RabbitMQ.
3. Evolución: P2 (funcional) → P3 (seguridad + baseline) → P4 (35 contenedores, 12 redes, 100% funcional).

---

## Bloque 2 — Seguridad: Vistas C&C y Despliegue (2 min · `1:00 – 3:00`)

### Slide 3 — Vista C&C (`1:00 – 2:00`, ~135 palabras)

> En **Seguridad**, aplicamos cinco escenarios formales de defensa en profundidad.
>
> En la **Vista de Componentes y Conectores**, el perímetro esta controlado por un proxy inverso junto a los patrones de canal seguro que impone TLS y redirige el 100 % de HTTP a HTTPS, envía HSTS, cifra WebSockets con `wss://` y que oculta _banners_, elimina cabeceras internas falsificadas y limita cargas a 6 MB.
>
> Detrás, las dos réplicas de `api-gateway` implementan **Rate Limiting** con un _Token Bucket_ atómico y **Token Revocation Blacklist (S5)**, ambos sobre la base de datos Al no guardar estado local en las réplicas, las cuotas y revocaciones tras _logout_ son globales en todo el clúster. Además, `JwtAuth` y `RateLimit` se ejecutan **antes** del `CircuitBreaker`, evitando que un ataque de fuerza bruta abra un disyuntor sano.

### Slide 4 — Vista de Despliegue (`2:00 – 3:00`, ~135 palabras)

> En la **Vista de Despliegue**, la seguridad se materializa en dos garantías clave.
>
> Primero, **mínima exposición (S2)**: aunque pasamos de 25 a **35 contenedores**, **solo `reverse-proxy`** publica los puertos `:80` y `:443` al _host_. Ningún contenedor nuevo —ni `gateway-2`, ni `consul`, ni las réplicas de base de datos, ni el clúster RabbitMQ— expone puertos directos.
>
> Segundo, **Network Segmentation (S3)** con **12 redes Docker**, 11 de ellas `internal: true`: `edge_net` aísla el borde; `gateway_net` confina a `consul` y los 7 servicios HTTP/WS; `broker_net` aísla a RabbitMQ; `redis_net` permite acceso solo a 4 servicios; y 8 redes `*_db_net` garantizan que cada almacén y su réplica WAL sean visibles únicamente para su servicio dueño.
>
> Todo fue re-verificado en P4 sin regresiones: **21/21** en S1, **0 expuestos** en S2, **136/136** en S3 y **35/35** en S4/S5 sobre el clúster.

**3 ideas ancla para recordar:**

1. C&C: S1 (TLS/HSTS/WSS), S2 (6 MB, sin banners), S4+S5 en Redis DB 1 compartido (antes del CB).
2. Despliegue: 35 contenedores pero **solo `:80/:443`** al host + **12 redes** (11 `internal: true`).
3. Evidencia sin regresiones: S1 21/21 · S2 0 expuestos · S3 136/136 · S4/S5 35/35.

---

## Bloque 3 — Rendimiento y Escalabilidad: Vistas C&C y Despliegue (2 min · `3:00 – 5:00`)

### Slide 5 — Diagnóstico Baseline P3 (`3:00 – 3:50`, ~115 palabras)

> Nuestras decisiones de **Rendimiento y Escalabilidad** parten del diagnóstico empírico con `k6` en el Prototipo 3.
>
> Como ven en la curva de estrés, la **rodilla de desempeño** apareció en **250 usuarios virtuales** (211,9 req/s y `p95` de 1,09 s); al subir a 500 y 2.000 VUs, el _throughput_ se estancó y los _timeouts_ escalaron hasta el 78 %.
>
> La telemetría reveló dos cuellos de botella concretos: primero, `GET /api/messages/nearby` no tenía `LIMIT` ni caché, devolviendo en promedio **753 mensajes (302 KB)** y hasta **4.117 mensajes** —moviendo 9,4 GB de JSON en 3 minutos y saturando `messages-db` al **646,9 % de CPU** y Nginx al **269 %**—; segundo, `auth` alcanzó **354,6 % de CPU** por el _hashing_ Argon2id.

### Slide 6 — Patrones P4 en C&C y Despliegue (`3:50 – 5:00`, ~155 palabras)

> Para resolver ambos cuellos de botella aplicamos dos patrones reflejados tanto en C&C como en Despliegue.
>
> Primero, **Load Balancer Pattern (P&S 1)** en dos niveles: en el borde, `reverse-proxy` balancea el tráfico hacia `gateway-1` y `gateway-2` usando `least_conn` —mejor que _round-robin_ porque un login Argon2id o un WebSocket pesan muy distinto a un `GET`—, con `keepalive 64` y detección pasiva `max_fails=3`. Hacia adentro, cada _gateway_ usa balanceo del lado del cliente (`lb://`) sobre Consul hacia los clústeres activo-activo de `auth ×2`, `messages ×2` y `network ×2`, paralelizando CPU.
>
> Segundo, **Cache-Aside Pattern (P&S 2)** en `messages` sobre **Redis DB 2**, cuantizando coordenadas por celda espacial según el radio con TTL de 20 s e **invalidación automática en O(1)** por época de super-celda al publicar o borrar, en modo _fail-open_. Sumado a `LIMIT` acotado (100/200) y compresión `gzip` nivel 5 en Nginx, eliminamos más del 90 % de la amplificación de tráfico de 9,4 GB.

**3 ideas ancla para recordar:**

1. Baseline P3: rodilla en 250 VUs; `messages-db` 646,9% CPU (9,4 GB sin `LIMIT`) y `auth` 354,6% CPU (Argon2id).
2. P&S 1 Load Balancer: Nginx `least_conn` + `keepalive 64` → `gateway ×2`, y `lb://` → `auth/messages/network ×2`.
3. P&S 2 Cache-Aside: Redis DB 2 + cuadrícula espacial + invalidación O(1) + `LIMIT` + `gzip` (>90% ahorro).

---

## Bloque 4 — Confiabilidad: Vistas C&C y Despliegue (2 min · `5:00 – 7:00`)

### Slide 7 — Rel 1 y Rel 2 (`5:00 – 6:00`, ~135 palabras)

> En **Confiabilidad**, la Vista C&C incorpora un cuarto plano: el **plano de control de disponibilidad**, soportado por cuatro patrones.
>
> Primero, **Replication Pattern — Hot Spare (Rel 1)**: duplicamos las dos bases críticas (`auth-db` y `messages-db`) mediante _streaming replication_ WAL asíncrona con _physical replication slots_ en sus mismas redes aisladas. Elegimos asíncrono para no bloquear escrituras del primario si cae la réplica, y promoción determinista con `pg_ctl promote` para evitar _split-brain_ con dos nodos. Medimos **0 bytes** de rezago, _replay_ en **≤ 1 ms**, promoción en **170–240 ms** y **0 % de pérdida**.
>
> Segundo, **Service Discovery (Rel 2)**: `consul` en `gateway_net` reemplaza las URLs estáticas de P3. Los 7 servicios se auto-registran con un script común y _healthcheck_ cada 5 s; en apagado ordenado hay **0 errores**, y si Consul cae, `LastKnownInstancesSupplier` mantiene vivo el enrutamiento.

### Slide 8 — Rel 3 y Rel 4 (`6:00 – 7:00`, ~135 palabras)

> Tercero, **Cluster Pattern (Rel 3)**: desplegamos `gateway`, `auth`, `messages` y `network` en modo **activo-activo ×2**, y eliminamos el punto único de fallo del _broker_ con un **clúster RabbitMQ de 3 nodos** usando **19/19 Quorum Queues sobre Raft**, detrás de un balanceador TCP `rabbitmq-lb` que conserva el alias `rabbitmq:5672` sin tocar los 9 clientes. Al matar simultáneamente `rabbitmq-2` con `SIGKILL` y detener `messages-2`, registramos **0 de 939 peticiones fallidas** y continuidad completa de publicación y moderación.
>
> Cuarto, **Circuit Breaker con Fallback y Timeout (Rel 4)**: en `gateway-1` y `gateway-2`, Resilience4j protege cada servicio con un disyuntor independiente y `TimeLimiter` de **3 segundos** frente a los 60 s anteriores. Si un servicio se cuelga, el disyuntor se abre, responde _fail-fast_ `503` en **p95 de 13 ms** sin afectar otras rutas y se auto-recupera en menos de 10 segundos.

**3 ideas ancla para recordar:**

1. Rel 1 (Hot Spare `auth-db`/`messages-db`, 0 B rezago, 170–240 ms promoción) + Rel 2 (Consul, `/health` 5 s, 0 errores en baja ordenada).
2. Rel 3 (App ×2 + RabbitMQ ×3 Quorum Raft + HAProxy → 0/939 errores en caída simultánea).
3. Rel 4 (Circuit Breaker Resilience4j por ruta en gateway: 3 s timeout, 13 ms fail-fast, auto-recuperación < 10 s).

---

## Bloque 5 — Interoperabilidad: Vista C&C (1 min · `7:00 – 8:00`)

### Slide 9 — Vista C&C (`7:00 – 8:00`, ~135 palabras)

> Por último, en **Interoperabilidad**, incorporamos en la Vista C&C el patrón **Adapter / Anti-Corruption Layer** con **Open-Standard Data Exchange** dentro de `services/messages`, sin alterar el esquema PostGIS ni el dominio.
>
> Hacia afuera, `GET /api/messages/nearby?format=geojson` o `Accept: application/geo+json` exporta un `FeatureCollection` **GeoJSON RFC 7946**. Un diseño clave es que la traducción ocurre **después** de Cache-Aside, así un mismo _hit_ de Redis DB 2 sirve tanto el JSON nativo como GeoJSON sin duplicar caché.
>
> Hacia adentro, `POST /api/interop/events` —protegido por HTTPS, JWT y Rate Limit— ingesta eventos **CloudEvents v1.0** con `Feature` GeoJSON, los valida, los deduplica 24 horas en Redis DB 2 por `source + id`, responde `202 Accepted` y dispara la coreografía normal de moderación; los errores cumplen **RFC 9457**. Verificamos **36/36 pruebas OK**, con ingesta `p95` de **29,8 ms** (muy bajo el límite de 200 ms) y 16/16 _payloads_ inválidos rechazados.

**3 ideas ancla para recordar:**

1. Patrón: Adapter / Anti-Corruption Layer en `messages/internal/interop/` (dominio aislado).
2. Salida GeoJSON RFC 7946 (post Cache-Aside) + Entrada CloudEvents v1.0 (dedup Redis DB 2 + moderación + errores RFC 9457).
3. Medido: 36/36 OK, ingesta `p95 = 29,8 ms` (< 200 ms), 16/16 inválidos rechazados.

---

## Bloque 6 — Demostración en Vivo (5 min · `8:00 – 13:00`)

### Checklist 10 minutos ANTES de presentar (¡muy importante!)

```bash
# 1. Estar en la rama integration con todo arriba y healthy (35/35 contenedores)
git branch --show-current   # debe mostrar: integration
docker compose up --build -d --wait
docker compose ps | wc -l   # verificar los 35 contenedores sanos

# 2. Confirmar que existen certificados locales (si no, generarlos antes)
ls nginx/certs/ca.pem nginx/certs/cert.pem

# 3. Abrir DOS cosas listas para Alt-Tab rápido:
#    - Navegador con docs/presentation/slides-p4.html (pantalla completa)
#    - Terminal con fuente GRANDE (18–20 pt) y los 2 comandos listos en historial
```

> **Tip clave para la rúbrica:** El profesor va a revisar que en **CADA** demo menciones explícitamente los **6 elementos**: **Fuente, Estímulo, Artefacto (SIN vs. CON patrón), Entorno, Respuesta y Medida de la respuesta**. Las Slides 10 y 11 ya muestran esa tabla en pantalla; léela resumida en 25 segundos y luego corre el script en vivo.

---

### Demo 1 — Rendimiento y Escalabilidad: P&S 2 Cache-Aside + LIMIT + Gzip (2,5 min · `8:00 – 10:30`)

**Slide 10 → Terminal**

1. **Enunciar los 6 elementos (30 s):**

   > Para el primer escenario en ejecución vamos a demostrar **Rendimiento y Escalabilidad (P&S 2: Cache-Aside + LIMIT + Gzip)**.
   >
   > - **Fuente:** clientes concurrentes consultando notas en una zona densa.
   > - **Estímulo:** consultas repetitivas a `GET /api/messages/nearby` en la misma celda espacial, seguidas de publicación y borrado de mensajes.
   > - **Artefacto SIN vs. CON patrón:** **sin** el patrón (en P3), `messages` iba siempre directo a PostGIS sin `LIMIT` ni `gzip`, devolviendo hasta 4.117 mensajes (>2,8 MB) y llevando `messages-db` al 646,9 % de CPU. **Con** el patrón (en P4), `messages-1/2` usa Cache-Aside en Redis DB 2 con cuantización espacial, invalidación O(1), paginación `LIMIT` y `gzip` en Nginx.
   > - **Entorno:** los 35 contenedores de P4 en operación normal por HTTPS.

2. **Ejecutar comando en terminal (45 s):**

   ```bash
   node scripts/test-cache-aside.mjs --insecure
   ```

3. **Qué señalar en vivo en la salida de terminal (Respuesta y Medida — 1 min 15 s):**
   - **MISS vs. HIT (contraste en vivo sin caché vs. con caché):**
     > Miren aquí: la primera consulta no está en caché (`X-Cache: MISS`), va a PostGIS y llena Redis DB 2. La segunda consulta —y observen esta tercera, **desplazada ~15 metros dentro de la misma celda espacial**— ya responde **`X-Cache: HIT`** sin tocar PostGIS, con caída directa en latencia (`INFO Latencia MISS=... ms | media HIT=... ms`).
   - **Paginación `LIMIT`:**
     > Aquí validamos `limit=2`, `limit=999` acotado a ≤ 200 y rechazo `400` en límites inválidos, eliminando las respuestas gigantes sin acotar de P3.
   - **Compresión `gzip` en el borde:**
     > Aquí `reverse-proxy` entrega `Content-Encoding: gzip` con el ahorro real de bytes reportado en consola.
   - **Invalidación O(1) y aislamiento DB 2:**
     > Al publicar un cuarto mensaje y al borrarlo con `DELETE`, la consulta inmediata devuelve `MISS` con el estado fresco **sin esperar el TTL de 20 segundos**, y confirmamos que las claves `geo:*` viven **solo en Redis DB 2** (0 en DB 0 y DB 1 de seguridad). **14 de 14 pruebas pasan.**

---

### Demo 2 — Confiabilidad: Rel 4 Circuit Breaker con Fallback y Timeout (2,5 min · `10:30 – 13:00`)

**Slide 11 → Terminal**

1. **Enunciar los 6 elementos (30 s):**

   > Ahora demostramos **Confiabilidad (Rel 4: Circuit Breaker con Fallback y Timeout)**.
   >
   > - **Fuente:** un microservicio aguas abajo del API Gateway (`reputation`).
   > - **Estímulo:** el servicio se cuelga de forma sostenida —lo simulamos con `docker compose pause reputation`— mientras hay tráfico concurrente hacia otras rutas.
   > - **Artefacto SIN vs. CON patrón:** **sin** disyuntor (en P3), cada petición a un servicio colgado quedaba retenida hasta el `proxy_read_timeout` de **60 segundos** de Nginx, agotando conexiones del gateway con riesgo de fallo en cascada. **Con** el patrón (en P4), `gateway-1` y `gateway-2` aplican Resilience4j con un disyuntor por servicio y `TimeLimiter` de 3 segundos.
   > - **Entorno:** operación normal sobre HTTPS con dos réplicas del gateway.

2. **Ejecutar comando en terminal (45 s):**

   ```bash
   NODE_EXTRA_CA_CERTS=nginx/certs/ca.pem node scripts/test-circuit-breaker.mjs
   ```

   _(Si en el portátil de la presentación usan certificado autofirmado temporal sin `ca.pem`, usar `--insecure`: `node scripts/test-circuit-breaker.mjs --insecure`.)_

3. **Qué señalar en vivo en la salida de terminal (Respuesta y Medida — 1 min 15 s):**
   - **Fase 0 (Línea base):** `gateway-1=CLOSED`, `gateway-2=CLOSED`, `/api/reputation/me` responde normal.
   - **Fase 1 y 2 (`pause reputation` → `CLOSED → OPEN`):**
     > Al pausar `reputation`, ninguna petición espera 60 segundos: el `TimeLimiter` corta la más lenta por debajo de **3 segundos** (~2,8 s), devuelve `503` con `degraded: true` y `Retry-After`, y al superar el 50 % de fallos el disyuntor se **abre** en ambas réplicas del gateway.
   - **Fase 3 (`OPEN` — _fail-fast_ y cero cascada):**
     > Con el circuito abierto, el gateway ya ni llama a `reputation`: responde en **p95 ~13 ms** (umbral < 50 ms). Y vean lo más importante: mientras `reputation` sigue colgado, `/api/messages/nearby` y `/api/profiles/me` siguen respondiendo **`200 OK`** en ~20–35 ms —**cero fallo en cascada**.
   - **Fase 4 (`unpause reputation` — recuperación automática):**
     > Al despausar el contenedor, ambas réplicas pasan automáticamente por **`OPEN → HALF_OPEN → CLOSED`** en menos de **10 segundos** sin intervención manual.

4. **Cierre (Slide 12, últimos 10 s):**
   > Con esto demostramos la arquitectura integral de GeoPicto verificada de punta a punta en sus 35 contenedores. Muchas gracias, quedamos atentos a sus preguntas.

---

## Plan B rápido (por si algo falla en el proyector o Docker)

- Si `test-circuit-breaker.mjs` falla por certificado, agregar `--insecure`.
- Si quieres un **tercer comando de respaldo** (o si preguntan por Load Balancer / Cluster):
  - Load Balancer: `./scripts/test-load-balancer.sh`
  - Cluster RabbitMQ + App: `./scripts/test-cluster.sh`
  - Interoperabilidad: `node scripts/test-interoperability.mjs --insecure`
- Si por algún motivo extremo no corre Docker en vivo, la evidencia JSON/texto real está guardada en `docs/prototypes/p4/evidencia/rel4-circuit-breaker.json` y en `docs/prototypes/p4/sections/`.

---

## Respuestas rápidas para preguntas frecuentes del profesor / curso

1. **¿Por qué usan `least_conn` en Nginx y no `round-robin`?**  
   Porque las peticiones en GeoPicto tienen costos muy heterogéneos: un `POST /login` (Argon2id ~230 ms) o un WebSocket abierto ocupan mucho más tiempo que un `GET` servido desde caché. `least_conn` evita acumular colas en una réplica ocupada y en empate funciona como _round-robin_.

2. **¿Por qué el Circuit Breaker está en `api-gateway` y no como _Service Mesh_ (sidecars)?**  
   Porque en GeoPicto los microservicios **no se llaman síncronamente entre sí** (solo se comunican por RabbitMQ). El único punto de invocación síncrona —y por tanto de fallo en cascada— es `api-gateway`; añadir un _mesh_ duplicaría contenedores y latencia sin beneficio.

3. **¿Por qué `JwtAuth` y `RateLimit` van antes del `CircuitBreaker`?**  
   Para que los `401` (token inválido/revocado) o `429` (ráfaga bloqueada) no cuenten como fallos del microservicio; de lo contrario, un atacante podría provocar una denegación de servicio abriendo los disyuntores de rutas sanas.

4. **¿Por qué la replicación PostgreSQL Hot Spare es asíncrona y no síncrona?**  
   Con solo 2 nodos (1 primario + 1 réplica), la replicación síncrona estricta bloquearía todas las escrituras del primario si la réplica se reinicia o cae, reduciendo la disponibilidad. Con _streaming_ asíncrono + _physical replication slot_ mantenemos rezago práctico ≤ 1 ms sin bloquear el primario, y usamos `pg_ctl promote` determinista para evitar _split-brain_ (en producción multi-nodo usaríamos Patroni + quórum de 3 nodos).

5. **¿No es Consul un punto único de fallo (SPOF) al tener 1 nodo?**  
   Lo reconocemos explícitamente como _trade-off_ del prototipo y lo mitigamos en código: `api-gateway` usa `LastKnownInstancesSupplier` (sigue enrutando con las últimas instancias sanas si Consul cae, verificado con 0/40 errores en `test-service-discovery.sh`), la consulta tiene _timeout_ de 1 s y la salud del gateway no depende de Consul. En producción se desplegarían 3 nodos Consul con quórum.

6. **¿Cómo evitan duplicar caché entre JSON nativo y GeoJSON?**  
   La traducción a GeoJSON RFC 7946 ocurre **después** de consultar Cache-Aside en Redis DB 2: Redis guarda el modelo interno de `messages`, y un mismo _hit_ sirve tanto a la app móvil (JSON) como a clientes GIS externos (GeoJSON), con `Vary: Accept`.
