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

### Slide 6 — Patrones P4 en C&C y Despliegue (`3:50 – 5:00`, ~145 palabras)

> Para atacar esos dos cuellos de botella aplicamos dos patrones.
>
> Primero, un **Load Balancer en dos niveles**. En la entrada, Nginx reparte el tráfico entre dos instancias del _gateway_ usando `least_conn` —es decir, manda cada petición al nodo más libre, algo clave porque un _login_ pesa mucho más que una consulta simple—. Por dentro, el _gateway_ reparte las llamadas entre dos réplicas activas de `auth`, `messages` y `network` para dividir la carga de CPU.
>
> Segundo, **Cache-Aside** en Redis DB 2 para las consultas cercanas. Agrupamos las coordenadas por zonas del mapa durante 20 segundos, y cuando alguien publica o borra un mensaje, invalidamos esa zona al instante. Además, pusimos un límite de 100 mensajes por consulta y compresión `gzip`.
>
> Al repetir las pruebas de P4 en el mismo equipo Apple M5, los resultados fueron claros: el tráfico en Nginx bajó **96 %** (de 9,4 GB a 377 MB), la CPU de `messages-db` cayó **79 %** (de 647 % a 136 %) y la latencia `p95` a 250 usuarios bajó **72 %** (de 1,09 s a 308 ms).

**3 ideas ancla para recordar:**

1. Baseline P3: rodilla en 250 VUs; `messages-db` 647 % CPU (9,4 GB) y `auth` 355 % CPU (Argon2id).
2. Solución P4: Nginx `least_conn` → `gateway ×2` → `auth/messages/network ×2`, más caché espacial en Redis DB 2 + `LIMIT` + `gzip`.
3. Resultado en el mismo M5: **−96 % tráfico TX**, **−79 % CPU en `messages-db`** y **−72 % en `p95` a 250 VUs**.

---

## Bloque 4 — Confiabilidad: Vistas C&C y Despliegue (2 min · `5:00 – 7:00`)

### Slide 7 — Rel 1 y Rel 2 (`5:00 – 6:00`, ~125 palabras)

> En **Confiabilidad** sumamos cuatro patrones para que el sistema siga operando aunque algo falle.
>
> El primero es **Replicación Hot Spare**. Duplicamos las dos bases de datos más críticas —`auth-db` y `messages-db`— con una copia en vivo que recibe los cambios en tiempo real dentro de sus mismas redes privadas. La replicación es asíncrona para que el servidor principal nunca se bloquee si la copia se cae. En las pruebas medimos **0 bytes** de atraso, recuperación en **170 a 240 milisegundos** y **cero datos perdidos**.
>
> El segundo es **Service Discovery con Consul**. Quitamos las direcciones fijas de los servicios: ahora cada uno se registra solo y reporta su salud cada 5 segundos. Si apagamos una instancia de forma ordenada hay **0 errores**, y si incluso Consul se cae, el _gateway_ guarda la última lista sana y sigue enrutando sin fallar.

### Slide 8 — Rel 3 y Rel 4 (`6:00 – 7:00`, ~130 palabras)

> El tercero es el **patrón Clúster**. Además de duplicar `gateway`, `auth`, `messages` y `network`, reemplazamos el único nodo de RabbitMQ por un **clúster de 3 nodos** con colas _Quorum_ sobre Raft, detrás de un balanceador TCP (`rabbitmq-lb`) para no cambiar nada en los clientes. Hicimos una prueba fuerte: matamos un nodo de RabbitMQ y detuvimos una réplica de `messages` al mismo tiempo; de **939 peticiones**, fallaron **cero**, y tanto la publicación como la moderación siguieron trabajando.
>
> El cuarto es **Circuit Breaker con Fallback y Timeout** en el _gateway_. Antes, si un servicio se colgaba, la petición quedaba esperando **60 segundos**. Ahora cortamos máximo a los **3 segundos** (medido en 2,8 s), abrimos el circuito y devolvemos un `503` controlado en **13 milisegundos** sin afectar el resto de la app. Cuando el servicio vuelve, se recupera solo en menos de 10 segundos.

**3 ideas ancla para recordar:**

1. Hot Spare (`auth-db` y `messages-db`, 0 B de rezago, 170–240 ms) + Consul (registro cada 5 s, 0 errores al apagar o si cae Consul).
2. Clúster (App ×2 + RabbitMQ ×3 Quorum Raft): **0 / 939 errores** en caída doble.
3. Circuit Breaker en _gateway_: pasa de esperar 60 s a cortar en 3 s y responder en **13 ms** sin caída en cascada.

---

## Bloque 5 — Interoperabilidad: Vista C&C (1 min · `7:00 – 8:00`)

### Slide 9 — Vista C&C (`7:00 – 8:00`, ~120 palabras)

> Por último, en **Interoperabilidad** agregamos un **Adapter** dentro del servicio `messages` para hablar estándares abiertos con aplicaciones externas de mapas, como QGIS o MapLibre, sin tocar nuestra base de datos ni nuestros eventos internos.
>
> Para **leer**, `GET /api/messages/nearby?format=geojson` entrega los mensajes en **GeoJSON**. Como la traducción se hace después del caché, reutilizamos el mismo Redis DB 2 sin guardar datos duplicados.
>
> Para **recibir datos externos**, `POST /api/interop/events` acepta eventos **CloudEvents**, pasa por la misma seguridad (HTTPS, JWT y Rate Limit), evita duplicados durante 24 horas en Redis y envía el mensaje al flujo normal de moderación; si algo viene mal, responde con errores estándar RFC 9457. Pasaron **36 de 36 pruebas**, con latencia `p95` de **29,8 ms** y los **16 envíos inválidos** rechazados sin tocar la base de datos.

**3 ideas ancla para recordar:**

1. Adapter en `messages`: el núcleo (PostGIS y RabbitMQ) no conoce GeoJSON ni CloudEvents.
2. Salida GeoJSON (reusa caché DB 2) + Entrada CloudEvents (dedup 24 h + misma moderación + errores RFC 9457).
3. Verificado: **36 / 36 OK**, ingesta `p95 = 29,8 ms` (< 200 ms) y 16 / 16 inválidos rechazados.

---

## Bloque 6 — Demostración en Vivo (5 min · `8:00 – 13:00`)

### Checklist 10 minutos ANTES de presentar (¡muy importante!)

```bash
# 1. Todo arriba y sano (35/35 contenedores)
docker compose up --build -d --wait
docker compose ps | wc -l

# 2. Confirmar que existen certificados locales
ls nginx/certs/ca.pem nginx/certs/cert.pem

# 3. Tener listas DOS ventanas para cambiar rápido (Alt-Tab / Cmd-Tab):
#    - Navegador con docs/presentation/slides-p4.html (pantalla completa con F)
#    - Terminal con letra grande (18–20 pt) y los 2 comandos en historial
```

> **Clave para la rúbrica:** En **cada** demo menciona los **6 elementos**: **Fuente, Estímulo, Artefacto (Sin vs. Con), Entorno, Respuesta y Medida**. En las Slides 10 y 11 ya están resumidos en tabla para que los digas en 25 segundos antes de correr el script.

---

### Demo 1 — Rendimiento y Escalabilidad: Cache-Aside + LIMIT + Gzip (2,5 min · `8:00 – 10:30`)

**Slide 10 → Terminal**

1. **Presentar los 6 elementos (30 s):**

   > En la primera demo vamos a probar **Cache-Aside, paginación y compresión**.
   >
   > - **Fuente y estímulo:** varios clientes consultando mensajes cercanos en una misma zona, y luego publicando y borrando un mensaje.
   > - **Sin vs. con el patrón:** antes en P3, cada consulta iba directo a PostGIS sin límite ni compresión, devolviendo respuestas enormes que llevaron la base de datos al 647 % de CPU. Ahora en P4, `messages` consulta primero Redis DB 2 por celda del mapa, limita a 100/200 resultados y Nginx comprime con `gzip`.
   > - **Entorno:** los 35 contenedores corriendo en operación normal por HTTPS.

2. **Ejecutar comando en terminal (45 s):**

   ```bash
   node scripts/test-cache-aside.mjs --insecure
   ```

3. **Qué explicar mientras corre (Respuesta y Medida — 1 min 15 s):**
   - **MISS vs. HIT:**
     > Vean aquí: la primera consulta no está en caché (`X-Cache: MISS`), va a PostGIS y la guarda en Redis DB 2. La segunda —y esta tercera movida 15 metros dentro de la misma zona— ya responden `X-Cache: HIT` mucho más rápido y sin tocar la base de datos.
   - **Límite de resultados (`LIMIT`):**
     > Aquí probamos `limit=2`, `limit=999` que se recorta automáticamente a 200, y un límite inválido que devuelve `400`.
   - **Compresión `gzip`:**
     > Aquí confirmamos que Nginx entrega `Content-Encoding: gzip` con más de 60 % de ahorro en tamaño.
   - **Invalidación inmediata y aislamiento:**
     > Al publicar un nuevo mensaje y al borrarlo, la consulta siguiente ya vuelve a ser `MISS` con el dato actualizado sin esperar los 20 segundos de expiración, y comprobamos que las claves del mapa viven solo en Redis DB 2, separadas de seguridad. **14 de 14 pruebas pasan.**

---

### Demo 2 — Confiabilidad: Circuit Breaker con Fallback (2,5 min · `10:30 – 13:00`)

**Slide 11 → Terminal**

1. **Presentar los 6 elementos (30 s):**

   > En la segunda demo vamos a probar el **Circuit Breaker**.
   >
   > - **Fuente y estímulo:** vamos a congelar el microservicio `reputation` con `docker compose pause` mientras otros usuarios siguen usando el resto de la aplicación.
   > - **Sin vs. con el patrón:** antes en P3, cada petición a un servicio colgado se quedaba esperando 60 segundos, acumulando conexiones en el _gateway_. Ahora en P4, cada servicio tiene su propio disyuntor con límite de 3 segundos y una respuesta de respaldo en memoria.
   > - **Entorno:** tráfico paralelo por HTTPS pasando por los dos _gateways_.

2. **Ejecutar comando en terminal (45 s):**

   ```bash
   NODE_EXTRA_CA_CERTS=nginx/certs/ca.pem node scripts/test-circuit-breaker.mjs
   ```

   _(Si usan certificado temporal sin `ca.pem`, correr con `--insecure`: `node scripts/test-circuit-breaker.mjs --insecure`.)_

3. **Qué explicar mientras corre (Respuesta y Medida — 1 min 15 s):**
   - **Fase 0 (Normal):**
     > Primero verificamos que ambos _gateways_ arrancan cerrados (`CLOSED`) y `/api/reputation/me` responde `200 OK`.
   - **Fase 1 (Pausar `reputation`):**
     > Al congelar el contenedor, nadie espera 60 segundos: el límite corta antes de 3 segundos (alrededor de 2,8 s), responde `503` indicando modo degradado y abre el circuito en los dos _gateways_.
   - **Fase 2 (Fail-fast y cero cascada):**
     > Ya con el circuito abierto, el _gateway_ ni intenta llamar a `reputation`: responde en **~13 ms**. Y lo más importante: mientras `reputation` sigue caído, `/messages/nearby` y `/profiles/me` siguen respondiendo **`200 OK`** normal —cero efecto dominó.
   - **Fase 3 (Recuperación automática):**
     > Al despausar `reputation`, el circuito prueba unas llamadas (`HALF_OPEN`) y vuelve solo a `CLOSED` en menos de 10 segundos sin tocar nada.

4. **Cierre (Slide 12, últimos 10 s):**
   > Con esto cerramos: GeoPicto quedó verificado de punta a punta en sus 35 contenedores y en todos los atributos de calidad, sin regresiones. Muchas gracias, quedamos atentos a sus preguntas.

---

## Plan B rápido (por si algo falla en el proyector o Docker)

- Si `test-circuit-breaker.mjs` falla por certificado, agregar `--insecure`.
- Comandos extra por si el profesor pide otra prueba:
  - Load Balancer: `./scripts/test-load-balancer.sh`
  - Cluster RabbitMQ + App: `./scripts/test-cluster.sh`
  - Interoperabilidad: `node scripts/test-interoperability.mjs --insecure`
- Si por algún motivo extremo Docker no corre en vivo, la evidencia guardada está en `docs/prototypes/p4/evidencia/rel4-circuit-breaker.json` y `performance/results/p4-m5/`.

---

## Respuestas rápidas para preguntas frecuentes

1. **¿Por qué usan `least_conn` en Nginx y no `round-robin`?**  
   Porque no todas las peticiones cuestan lo mismo: un _login_ (Argon2id) o un WebSocket ocupan más tiempo que un `GET` en caché. `least_conn` manda el tráfico a la réplica menos ocupada y evita formar colas.

2. **¿Por qué en la comparativa P4 en M5 la rodilla bajó de 250 a 100 VUs y el goodput pico fue 204 vs. 248 RPS?**  
   Por dos razones claras de correr todo en un solo portátil (10 vCPUs): primero, P4 levanta **35 contenedores** (10 más que P3: clúster RabbitMQ, réplicas de BD, Consul y doble _gateway_) compitiendo por los mismos núcleos; segundo, al pasar de 0 a 250 VUs de golpe, el Circuit Breaker se abrió los primeros 10 s para proteger `nearby` (los últimos 20 s corrieron con 0 % error y `p95` de 49 ms). Además, al eliminar el cuello de botella de `messages-db` (−79 % CPU), el cuello se movió al _hashing_ de `auth` (~589 % CPU). Aun así, a 250 VUs el `p95` bajó 72 % y a 2.000 VUs el _goodput_ útil subió 19 % con `p50` de 161 ms frente a 4,8 s en P3.

3. **¿Por qué el Circuit Breaker está en `api-gateway` y no en un _Service Mesh_?**  
   Porque los microservicios no se llaman síncronamente entre sí (solo usan RabbitMQ). El único punto de llamadas síncronas es el _gateway_; poner _sidecars_ solo sumaría contenedores y latencia sin beneficio.

4. **¿Por qué `JwtAuth` y `RateLimit` van antes del `CircuitBreaker`?**  
   Para que rechazos de seguridad (`401` o `429`) nunca cuenten como fallos del microservicio; así un atacante no puede abrir un circuito sano haciendo fuerza bruta.

5. **¿Por qué la replicación Hot Spare es asíncrona y no síncrona?**  
   Con solo 2 nodos (primario + réplica), el modo síncrono bloquearía todas las escrituras si la réplica se reinicia. En asíncrono el rezago medido fue 0 bytes sin frenar al primario, y promovemos con `pg_ctl promote` para evitar _split-brain_.

6. **¿Consul con 1 nodo no es un punto único de fallo?**  
   Es un _trade-off_ del prototipo mitigado en código: el _gateway_ usa `LastKnownInstancesSupplier` y sigue enrutando con la última lista sana si Consul cae (probado con 0/40 errores). En producción se desplegarían 3 nodos Consul.

7. **¿Cómo evitan duplicar caché entre JSON normal y GeoJSON?**  
   Redis DB 2 guarda el modelo interno de `messages`, y la conversión a GeoJSON ocurre después de leer el caché. Así el mismo dato guardado sirve para la app y para clientes GIS externos.
