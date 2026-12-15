# Guía de Ejecución — Demo en Vivo GeoPicto (5 minutos)

Runbook operativo paso a paso para preparar, ensayar y ejecutar sin fallos la demostración en vivo de **Rendimiento y Escalabilidad** (`P&S 2: Cache-Aside + LIMIT 100 + Gzip`) y **Confiabilidad** (`Rel 4: Circuit Breaker`), evidenciando los **6 elementos del escenario de calidad** (*fuente, estímulo, artefacto con/sin patrón, entorno, respuesta y medida de la respuesta*).

---

## 1. Preparación previa (15 minutos antes de exponer)

### Paso 1.1 — Verificar rama y actualizar cambios del equipo

Abre una terminal en la raíz del proyecto (`swarch-project`) y ejecuta:

```bash
cd /Users/diegomellizo/Documents/Semestre-2026-2/Arquisoft/swarch-project
git branch --show-current
git pull
```

- Debe mostrar `integration` (o `main` si el equipo ya cerró el merge final).
- Verifica que tienes las dos gráficas de recursos para el contraste **P3 (sin patrón)** vs. **P4 (con patrón)**:

```bash
ls -lh performance/results/p3-hardened/charts/05_resources_cpu_ram_top.png \
       performance/results/p4-redesigned/charts/05_resources_cpu_ram_top.png
```

> **Nota importante:** Al momento de crear esta guía, `performance/results/p3-hardened/charts/05_resources_cpu_ram_top.png` ya está en el repositorio, pero `performance/results/p4-redesigned/` todavía no había sido subido al remoto. Si el `ls` dice que no existe `p4-redesigned`, haz `git pull` cuando tu compañero haga `push` o pídele que te pase esa imagen directamente y guárdala en `performance/results/p4-redesigned/charts/05_resources_cpu_ram_top.png`.

### Paso 1.2 — Verificar certificados TLS locales

Comprueba que existan los certificados en `nginx/certs/`:

```bash
ls nginx/certs/ca.pem nginx/certs/cert.pem nginx/certs/key.pem
```

Si alguno faltara, genéralos con:

```bash
./scripts/generate-certs.sh
```

### Paso 1.3 — Levantar los 35 contenedores y confirmar estado `healthy`

Arranca Docker Desktop y levanta todo el stack (esperando automáticamente a que los *healthchecks* pasen):

```bash
docker compose up --build -d --wait
```

Verifica que los **35 contenedores** estén arriba y saludables:

```bash
docker compose ps
docker compose ps --format "{{.Name}}\t{{.State}}\t{{.Health}}" | grep -v "healthy"
```

*(El segundo comando debería salir vacío o mostrar únicamente servicios sin healthcheck explícito pero en estado `running`; ningún contenedor debe estar `exited`, `restarting`, `paused` o `unhealthy`.)*

Comprueba el borde HTTPS:

```bash
curl -sk https://localhost/healthz
```

Debe responder `ok` (HTTP 200).

### Paso 1.4 — Preparar las ventanas para la exposición (macOS)

1. **Abre las dos gráficas comparativas** en Vista Previa (*Preview*) para tenerlas a un `Cmd + Tab`:
   ```bash
   open performance/results/p3-hardened/charts/05_resources_cpu_ram_top.png \
        performance/results/p4-redesigned/charts/05_resources_cpu_ram_top.png
   ```
2. **Prepara la terminal:**
   - Aumenta la fuente (`Cmd + +` varias veces, ~18–20 pt) para que el salón lea la salida sin esfuerzo.
   - Limpia la pantalla (`clear`).
   - Opcional: ejecuta un ensayo completo de ambos scripts **antes de pasar al frente** para verificar que todo termina en verde y dejar el historial listo con flecha arriba.

---

## 2. Ejecución Paso a Paso en Vivo (5:00 minutos)

### Parte 1 — Rendimiento y Escalabilidad: *Cache-Aside + LIMIT 100 + Gzip* (`0:00 – 2:15`)

#### `0:00 – 0:45` · Plantear los 6 elementos + contraste "SIN patrón"
Muestra la gráfica **`p3-hardened/charts/05_resources_cpu_ram_top.png`** y enuncia:
- **Fuente:** Usuarios concurrentes consultando el mapa (`k6` / clientes móviles).
- **Estímulo:** Ráfagas de `GET /api/messages/nearby` en zonas densas (ej. UNAL con >3.900 mensajes).
- **Artefacto SIN patrón (P3):** `messages` iba directo a `messages-db` (PostGIS) sin caché, sin `LIMIT` ni `gzip`, devolviendo hasta **4.117 mensajes (302,1 KB prom.)** y llevando `messages-db` a **646,9 % CPU pico** y `reverse-proxy` a **269,1 % CPU**.
- **Artefacto CON patrón (P4):** `messages-1/2` con **Cache-Aside en Redis DB 2** (cuadrícula espacial + TTL 20 s + invalidación O(1) en escritura/borrado), `LIMIT 100` y `gzip` en Nginx.
- **Entorno:** Operación normal sobre los 35 contenedores en Docker Compose detrás de `reverse-proxy` (`https://localhost`).

#### `0:45 – 1:45` · Ejecutar el script en vivo

Cambia a la terminal y ejecuta:

```bash
node scripts/test-cache-aside.mjs --insecure
```

**Qué señalar en la consola a medida que imprime (~20–30 s):**

| Línea / Bloque en consola | Qué explicar en voz alta |
| :--- | :--- |
| `OK primera consulta devuelve X-Cache: MISS` | Sin dato en caché → consulta a PostGIS y llena Redis DB 2. |
| `OK segunda consulta identica devuelve X-Cache: HIT` | Ya responde desde Redis sin tocar PostGIS. |
| `OK consulta desplazada ~15 m en la misma celda espacial devuelve X-Cache: HIT` | Cuantización espacial: usuarios cercanos reutilizan la misma entrada. |
| `INFO Latencia MISS=... ms \| media HIT=... ms` | Reducción directa de latencia en lecturas calientes. |
| `OK paginacion ?limit=2 ...` / `?limit=999 se acota a <= 200` / `rechaza ... con 400` | Paginación acotada: adiós a las respuestas de 4.117 mensajes de P3. |
| `OK compresion gzip activa en reverse-proxy (... B vs ... B, ahorro ...%)` | Compresión HTTP real en el borde (`Content-Encoding: gzip`). |
| `OK invalidacion tras publicacion ... MISS` y `OK invalidacion tras DELETE ... MISS` | Invalidación automática O(1) al publicar o borrar, sin esperar el TTL de 20 s. |
| `OK aislamiento Redis DB 2: N claves geo:* en DB 2 y 0 en DB 0/DB 1` | Aislamiento estricto: la caché no interfiere con DB 0 (tiempo real) ni DB 1 (seguridad S4/S5). |

#### `1:45 – 2:15` · Cerrar con Respuesta y Medida de Respuesta
Muestra la gráfica **`p4-redesigned/charts/05_resources_cpu_ram_top.png`** y concluye:
- **Respuesta:** Las lecturas calientes se sirven desde Redis DB 2 sin tocar PostGIS y las respuestas viajan acotadas y comprimidas.
- **Medida de la respuesta (P3 vs. P4 en `p4-redesigned`):**
  - `messages-db-primary`: **646,9 % → 129,8 % CPU pico** y **4,8 GB → 104 MB** de red.
  - Payload medio: **302,1 KB → 27,4 KB**.
  - *Throughput* máximo bajo estrés: **335,6 → 634,25 req/s (+89 %)**.

---

### Parte 2 — Confiabilidad: *Circuit Breaker Pattern* (`2:15 – 4:45`)

#### `2:15 – 2:55` · Plantear los 6 elementos + contraste "SIN patrón"
- **Fuente:** Falla interna o degradación de latencia en el microservicio `reputation`.
- **Estímulo:** El contenedor `reputation` queda colgado (`docker compose pause reputation`: acepta TCP pero no responde) mientras llegan peticiones a `/api/reputation/me`.
- **Artefacto SIN patrón (P3):** `api-gateway` reenviaba todo y esperaba hasta el `proxy_read_timeout` de Nginx (**60 s**), agotando conexiones y propagando lentitud (*cascading failure*).
- **Artefacto CON patrón (P4):** `gateway-1` y `gateway-2` con **Resilience4j Circuit Breaker** (ventana de 10 llamadas, umbral de fallo 50 %, `TimeLimiter` 3 s, espera en `OPEN` 10 s) y `FallbackController`.
- **Entorno:** Operación normal sobre HTTPS detrás de `reverse-proxy` con las 2 réplicas del gateway.

#### `2:55 – 4:20` · Ejecutar la inyección de falla en vivo

Limpia la pantalla si quieres (`clear`) y ejecuta:

```bash
node scripts/test-circuit-breaker.mjs --insecure --service reputation --fault pause
```

*(Alternativa validando contra la CA local sin `--insecure`: `NODE_EXTRA_CA_CERTS=nginx/certs/ca.pem node scripts/test-circuit-breaker.mjs --service reputation --fault pause`.)*

**Qué narrar en cada fase conforme aparece en pantalla (~45–60 s):**

| Fase en consola | Qué explicar en voz alta |
| :--- | :--- |
| `0. Linea base` (`gateway-1=CLOSED gateway-2=CLOSED`) | Estado sano inicial: `/api/reputation/me` responde `200 OK` y los disyuntores están cerrados. |
| `1. Falla: docker compose pause reputation` | Inyección de falla real en vivo: el servicio acepta conexiones pero queda colgado. |
| `2. CLOSED -> OPEN` (`TimeLimiter 3000 ms`, `degraded: true`, `Retry-After`) | Ninguna petición queda colgada 60 s: se corta en ≤ 3 s con fallback `503` y al superar 50 % de fallos ambos gateways pasan a **`OPEN`**. |
| `3. OPEN: fallo rapido y sin cascada` (`p95 < 50 ms`, `nearby 200`, `profiles/me 200`) | Con el circuito abierto responde *fail-fast* sin tocar `reputation` (p95 ~13 ms) y las demás rutas siguen **`200 OK`** (**0 % de fallos en cascada**). |
| `4. Recuperacion: docker compose unpause reputation` (`OPEN -> HALF_OPEN -> CLOSED`) | Se despausa `reputation`; pasados 10 s prueba 3 llamadas en **`HALF_OPEN`** y vuelve solo a **`CLOSED`**. |

#### `4:20 – 4:45` · Cerrar con Respuesta y Medida de Respuesta
- **Respuesta:** El Gateway corta llamadas al servicio colgado en el disyuntor, responde un fallback controlado y se recupera automáticamente al restaurarse el servicio.
- **Medida de la respuesta:** De **60.000 ms** de bloqueo sin disyuntor pasa a **≤ 3.000 ms** en la transición y **`< 50 ms` (`p95`)** en `OPEN`, manteniendo **0 % de error** en las demás rutas.

---

### Cierre (`4:45 – 5:00`)

> *"Con esto evidenciamos en ejecución que las tácticas de P4 eliminan el cuello de botella de base de datos/red y aíslan fallos sin degradar el resto de GeoPicto, manteniendo activos los 5 escenarios de seguridad de P3."*

---

## 3. Contingencia y resolución rápida de problemas

| Problema | Solución inmediata |
| :--- | :--- |
| El tiempo va muy justo en la Parte 1 | Ejecutar con `--skip-redis-check` para ahorrar unos segundos: `node scripts/test-cache-aside.mjs --insecure --skip-redis-check` |
| `reputation` quedó pausado de una prueba anterior | El script lo restaura solo (incluso con `Ctrl+C`), pero si hiciera falta: `docker compose unpause reputation && docker compose start reputation` |
| Error de certificado TLS con Node | Usar siempre `--insecure` en ambos comandos (ya incluido arriba) |
| Algún contenedor quedó `unhealthy` antes de empezar | Reiniciar solo ese servicio (`docker compose restart <servicio>`) o verificar con `docker compose up -d --wait` |
| Quieres comprobar ambos comandos en un ensayo rápido antes de exponer | `node scripts/test-cache-aside.mjs --insecure && node scripts/test-circuit-breaker.mjs --insecure --service reputation --fault pause` |

---

## 4. Comandos copy-paste de la demo (resumen de bolsillo)

```bash
# Antes de empezar (verificar 35/35 contenedores)
docker compose ps
open performance/results/p3-hardened/charts/05_resources_cpu_ram_top.png \
     performance/results/p4-redesigned/charts/05_resources_cpu_ram_top.png

# Demo 1 (0:45 - 1:45): Rendimiento y Escalabilidad — Cache-Aside + LIMIT + Gzip
node scripts/test-cache-aside.mjs --insecure

# Demo 2 (2:55 - 4:20): Confiabilidad — Circuit Breaker (pause -> OPEN -> HALF_OPEN -> CLOSED)
node scripts/test-circuit-breaker.mjs --insecure --service reputation --fault pause
```
