#!/usr/bin/env bash
# =============================================================================
# P4 - Reliability, Escenario 2: Service Discovery Pattern
# =============================================================================
# Verifica que los 7 servicios enrutados se registran solos en Consul y que el
# gateway enruta unicamente a instancias sanas, sin intervencion manual.
#
# Fases:
#   1. Registro       -> consul sano, sin puertos al host y solo en gateway_net;
#                        los 7 servicios con al menos una instancia "passing".
#   2. Enrutamiento   -> peticiones reales por el reverse proxy a los 7 servicios.
#   3. Replica        -> con 2 instancias de auth, ambas reciben trafico.
#   4. Caida abrupta  -> "docker kill" de una replica con trafico continuo: se
#                        mide cuanto tarda en quedar "critical" y cuanto tarda el
#                        gateway en dejar de enviarle trafico. Despues, 0 errores.
#   5. Recuperacion   -> la replica arranca y vuelve a recibir trafico sola.
#   6. Apagado limpio -> "docker stop" con trafico continuo: se desregistra y no
#                        hay ningun error.
#   7. Consul caido   -> el gateway sigue sano y atendiendo con las ultimas
#                        instancias conocidas; al volver Consul, se re-registran.
#
# Con "stop" la instancia DESAPARECE del catalogo (se desregistra); solo una
# caida abrupta la deja en "critical". Por eso hay dos fases distintas.
#
# Uso (con el sistema levantado: docker compose up --build --wait):
#   ./scripts/test-service-discovery.sh
#
# En P4 auth corre con dos replicas fijas (auth-1/auth-2, Cluster Pattern). Si
# al arrancar falta alguna, este script las levanta y al terminar restaura el
# estado normal de dos replicas; si ya estan ambas, usa las existentes.
#
# Codigo de salida: 0 solo si todas las verificaciones dan OK.
# Requiere: bash, curl, docker compose.
# =============================================================================
set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

BASE_URL="${BASE_URL:-https://localhost}"
REQUESTS="${REQUESTS:-40}"
SERVICES=(auth messages network profile rating reputation socket-gateway)
TARGET="auth"
# Segundos maximos hasta dejar de enrutar a una replica caida:
# check (5 s) + timeout del check (3 s) + cache del gateway (5 s) + margen.
MAX_WINDOW_S="${MAX_WINDOW_S:-15}"

# -k: certificado autofirmado (la validacion TLS es el Escenario S1).
CURL=(curl -sk --max-time 10)

if [[ -t 1 ]]; then
  RED=$'\e[31m'; GREEN=$'\e[32m'; YELLOW=$'\e[33m'; BOLD=$'\e[1m'; DIM=$'\e[2m'; RESET=$'\e[0m'
else
  RED=""; GREEN=""; YELLOW=""; BOLD=""; DIM=""; RESET=""
fi

passed=0
failed=0
ok()   { passed=$((passed + 1)); printf '%s[OK]%s    %s\n' "$GREEN" "$RESET" "$1"; }
fail() { failed=$((failed + 1)); printf '%s[FALLA]%s %s\n' "$RED" "$RESET" "$1"; }
info() { printf '%s        %s%s\n' "$DIM" "$1" "$RESET"; }
section() { printf '\n%s== %s ==%s\n' "$BOLD" "$1" "$RESET"; }
summary() {
  section "Resumen"
  printf '%d OK, %d FALLA\n' "$passed" "$failed"
  (( failed == 0 ))
}

TMP=$(mktemp -d)
victim=""; victim_down=0; scaled=0; consul_down=0; traffic_pids=()

# Deja el sistema como estaba aunque el script se interrumpa.
cleanup() {
  (( ${#traffic_pids[@]} )) && kill "${traffic_pids[@]}" 2>/dev/null
  (( consul_down )) && docker compose start consul >/dev/null 2>&1
  (( victim_down )) && docker start "$victim" >/dev/null 2>&1
  if (( scaled )); then
    printf '\n%sRestaurando las 2 replicas de %s...%s\n' "$YELLOW" "$TARGET" "$RESET"
    docker compose up -d --no-deps --no-recreate auth-1 auth-2 >/dev/null 2>&1
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT

# --- Consul: no se publica al host, se consulta desde su contenedor ----------
consul_get() { docker compose exec -T consul curl -s "http://127.0.0.1:8500$1" 2>/dev/null; }

# IDs registrados de un servicio, en cualquier estado.
instances_of() {
  consul_get "/v1/agent/services" | grep -oE "\"ID\": ?\"$1-[0-9a-f]{12}\"" | grep -oE "$1-[0-9a-f]{12}"
}

# passing | warning | critical | (vacio: no registrada)
status_of() {
  consul_get "/v1/agent/health/service/id/$1?format=text" | grep -oE '^(passing|warning|critical)'
}

passing_of() {
  local id
  for id in $(instances_of "$1"); do
    [[ "$(status_of "$id")" == passing ]] && echo "$id"
  done
}

wait_status() { # wait_status id estado timeout_s ("" = no registrada)
  local deadline=$((SECONDS + $3))
  while (( SECONDS < deadline )); do
    [[ "$(status_of "$1")" == "$2" ]] && return 0
    sleep 0.3
  done
  return 1
}

# --- Trafico -----------------------------------------------------------------
now_ms() { date +%s%3N; }
TOKEN=""
RUN_ID="sd$(date +%s)$RANDOM"

code_of() { # code_of METODO ruta [json]
  "${CURL[@]}" -o /dev/null -w '%{http_code}' -X "$1" -H "Authorization: Bearer $TOKEN" \
    ${3:+-H 'Content-Type: application/json' -d "$3"} "${BASE_URL}$2"
}

# GET /api/auth/profile lo responde auth (el gateway no valida el JWT en esa
# ruta) y no tiene Rate Limiting. La etiqueta permite buscarlo en sus logs.
send_batch() { # send_batch etiqueta n -> imprime los codigos HTTP
  local i
  for ((i = 1; i <= $2; i++)); do
    code_of GET "/api/auth/profile?sd=${RUN_ID}-$1"; echo
  done
}

count_errors() { grep -vc '^200$' <<<"$1" || true; }

served_by() { # served_by id-en-consul etiqueta
  docker logs "${1##*-}" 2>&1 | grep -c "sd=${RUN_ID}-$2" || true
}

# Trafico continuo con varios clientes en paralelo (una peticion lenta no oculta
# a las demas). Escribe "<ms de envio> <ms de fin> <codigo>" por peticion.
CLIENTS="${CLIENTS:-4}"
start_traffic() {
  local w
  for ((w = 1; w <= CLIENTS; w++)); do
    while [[ ! -e "$TMP/stop" ]]; do
      t=$(now_ms); c=$(code_of GET "/api/auth/profile?sd=${RUN_ID}-$1"); printf '%s %s %s\n' "$t" "$(now_ms)" "$c"
    done >"$TMP/$1.$w" &
    traffic_pids+=($!)
  done
}
stop_traffic() { # une los registros en $TMP/<etiqueta>
  touch "$TMP/stop"; wait "${traffic_pids[@]}"; traffic_pids=(); rm -f "$TMP/stop"
  cat "$TMP/$1".* >"$TMP/$1"
}

seconds() { awk -v ms="$1" 'BEGIN { printf "%.1f", ms / 1000 }'; }

printf '%sReliability 2 - Service Discovery Pattern (Consul)%s\n' "$BOLD" "$RESET"

# -----------------------------------------------------------------------------
section "1. Registro de servicios"
# -----------------------------------------------------------------------------
cid=$(docker compose ps -q consul 2>/dev/null)
if [[ -z "$cid" || "$(docker inspect -f '{{.State.Health.Status}}' "$cid")" != healthy ]]; then
  fail "consul no esta sano"
  printf '\nLevanta el sistema con: docker compose up --build --wait\n'
  exit 1
fi
ok "consul esta sano"

ports=$(docker port "$cid")
if [[ -z "$ports" ]]; then ok "consul no publica puertos al host (S2)"; else fail "consul publica puertos: $ports"; fi

nets=$(docker inspect -f '{{range $n, $_ := .NetworkSettings.Networks}}{{$n}} {{end}}' "$cid")
if [[ "$nets" =~ ^[^\ ]*gateway_net\ $ ]]; then
  ok "consul esta unicamente en gateway_net (S3)"
else
  fail "consul esta en otras redes: $nets"
fi

for s in "${SERVICES[@]}"; do
  n=$(passing_of "$s" | wc -l | tr -d ' ')
  if (( n > 0 )); then ok "$s: $n instancia(s) passing"; else fail "$s no tiene instancias passing"; fi
done
(( failed > 0 )) && { summary; exit 1; }

# -----------------------------------------------------------------------------
section "2. El gateway resuelve lb://<servicio> para los 7 servicios"
# -----------------------------------------------------------------------------
user="sd_$(date +%s)"
TOKEN=$("${CURL[@]}" -X POST -H 'Content-Type: application/json' \
  -d "{\"username\":\"$user\",\"email\":\"$user@example.com\",\"password\":\"secreto123\"}" \
  "${BASE_URL}/api/auth/register" | grep -oE '"(accessToken|access_token|token)": ?"[^"]+"' | head -1 | sed -E 's/.*"([^"]+)"$/\1/')
if [[ -z "$TOKEN" ]]; then
  fail "no se pudo registrar un usuario de prueba en /api/auth/register"
  summary; exit 1
fi

check_route() { # check_route servicio METODO ruta [json]
  local code
  code=$(code_of "$2" "$3" "${4:-}")
  if [[ "$code" =~ ^2 ]]; then ok "$1: $2 ${3%%\?*} -> $code"; else fail "$1: $2 ${3%%\?*} -> $code"; fi
}
check_route auth           GET  "/api/auth/profile"
check_route messages       GET  "/api/messages/nearby?lat=4.6371&lng=-74.0834&radius=500"
check_route network        POST "/api/network/graphql" '{"query":"{ __typename }"}'
check_route profile        GET  "/api/profiles/search?q=sd"
check_route rating         POST "/api/ratings/messages/batch" '{"messageIds":["00000000-0000-4000-8000-000000000000"]}'
check_route reputation     GET  "/api/reputation/leaderboard"
check_route socket-gateway POST "/api/socket/tickets"

# -----------------------------------------------------------------------------
section "3. Una replica nueva entra sola al balanceo"
# -----------------------------------------------------------------------------
if (( $(passing_of "$TARGET" | wc -l) < 2 )); then
  info "faltan replicas de $TARGET: se garantizan auth-1 y auth-2"
  scaled=1
  docker compose up -d --no-deps --no-recreate auth-1 auth-2 >/dev/null 2>&1
fi
deadline=$((SECONDS + 90))
while (( $(passing_of "$TARGET" | wc -l) < 2 && SECONDS < deadline )); do sleep 1; done

# La victima es la replica con el nombre de contenedor mas alto (p. ej. auth-2).
victim_id=""; victim_name=""; survivor_id=""
for id in $(passing_of "$TARGET"); do
  name=$(docker inspect -f '{{.Name}}' "${id##*-}")
  if [[ "$name" > "$victim_name" ]]; then survivor_id=$victim_id; victim_id=$id; victim_name=$name; else survivor_id=$id; fi
done
if [[ -z "$survivor_id" ]]; then
  fail "no hay dos instancias passing de $TARGET"
  summary; exit 1
fi
victim=${victim_id##*-}; victim_name=${victim_name#/}
ok "hay dos instancias passing de $TARGET"
info "replica que se va a detener: $victim_name ($victim_id)"

sleep 6  # cache de instancias del gateway (5 s)
codes=$(send_batch spread "$REQUESTS")
errors=$(count_errors "$codes"); a=$(served_by "$survivor_id" spread); b=$(served_by "$victim_id" spread)
if (( errors == 0 && a > 0 && b > 0 )); then
  ok "$REQUESTS peticiones repartidas entre las instancias ($a y $b), sin errores"
else
  fail "reparto incorrecto: $a y $b peticiones, $errors errores"
fi

# -----------------------------------------------------------------------------
section "4. Caida abrupta de una replica (docker kill)"
# -----------------------------------------------------------------------------
start_traffic crash
sleep 2
victim_down=1
docker kill "$victim" >/dev/null
t0=$(now_ms)
if wait_status "$victim_id" critical 20; then
  t_critical=$(( $(now_ms) - t0 ))
  ok "Consul marco la instancia como critical en $(seconds "$t_critical") s"
else
  fail "Consul no marco la instancia como critical en 20 s"
fi
while (( $(now_ms) - t0 < MAX_WINDOW_S * 1000 )); do sleep 0.5; done
stop_traffic crash

total=$(wc -l <"$TMP/crash" | tr -d ' ')
errors=$(awk '$3 != 200' "$TMP/crash" | wc -l | tr -d ' ')
# Ventana: desde la caida hasta el envio de la ultima peticion que fallo.
last=$(awk '$3 != 200 && $1 > t { t = $1 } END { print t + 0 }' "$TMP/crash")
slowest=$(awk '$3 != 200 && $2 - $1 > m { m = $2 - $1 } END { print m + 0 }' "$TMP/crash")
window=$(( last > t0 ? last - t0 : 0 ))
info "trafico continuo ($CLIENTS clientes): $errors de $total peticiones fallaron durante la deteccion"
info "la peticion fallida mas lenta tardo $(seconds "$slowest") s; codigos: $(awk '$3 != 200 { print $3 }' "$TMP/crash" | sort | uniq -c | xargs)"
if (( window < (MAX_WINDOW_S - 2) * 1000 )); then
  ok "el gateway dejo de enrutar a la replica caida en $(seconds "$window") s"
else
  fail "seguia habiendo errores a los $(seconds "$window") s de la caida"
fi

codes=$(send_batch aftercrash "$REQUESTS")
errors=$(count_errors "$codes"); n=$(served_by "$survivor_id" aftercrash)
if (( errors == 0 && n == REQUESTS )); then
  ok "tras la ventana: $REQUESTS/$REQUESTS peticiones atendidas por la instancia viva"
else
  fail "tras la ventana: $errors errores; la instancia viva atendio $n/$REQUESTS"
fi

# -----------------------------------------------------------------------------
section "5. La replica se recupera sin intervencion"
# -----------------------------------------------------------------------------
docker start "$victim" >/dev/null
t0=$(now_ms)
if wait_status "$victim_id" passing 90; then
  victim_down=0
  ok "volvio a passing en $(seconds $(( $(now_ms) - t0 ))) s desde el arranque"
else
  fail "no volvio a passing en 90 s"
fi
sleep 6
codes=$(send_batch rejoin "$REQUESTS")
errors=$(count_errors "$codes"); n=$(served_by "$victim_id" rejoin)
if (( errors == 0 && n > 0 )); then
  ok "vuelve a recibir trafico ($n/$REQUESTS), sin errores"
else
  fail "tras reincorporarse: $n/$REQUESTS peticiones y $errors errores"
fi

# -----------------------------------------------------------------------------
section "6. Apagado ordenado de una replica (docker stop)"
# -----------------------------------------------------------------------------
start_traffic graceful
sleep 2
victim_down=1
docker stop --time 30 "$victim" >/dev/null
sleep 3
stop_traffic graceful

if [[ -z "$(status_of "$victim_id")" ]]; then
  ok "la instancia se desregistro de Consul con SIGTERM"
else
  fail "la instancia sigue en el catalogo despues de SIGTERM"
fi
total=$(wc -l <"$TMP/graceful" | tr -d ' ')
errors=$(awk '$3 != 200' "$TMP/graceful" | wc -l | tr -d ' ')
if (( errors == 0 && total > 0 )); then
  ok "0 de $total peticiones fallaron durante el apagado"
else
  fail "$errors de $total peticiones fallaron durante el apagado"
fi

docker start "$victim" >/dev/null
if wait_status "$victim_id" passing 90; then
  victim_down=0
  ok "al arrancar se registro de nuevo"
else
  fail "no se registro de nuevo en 90 s"
fi

# -----------------------------------------------------------------------------
section "7. Caida de Consul (registro no disponible)"
# -----------------------------------------------------------------------------
sleep 6
consul_down=1
docker compose stop consul >/dev/null 2>&1
sleep 12  # mas que la cache del gateway (5 s)
codes=$(send_batch noconsul "$REQUESTS")
errors=$(count_errors "$codes")
if (( errors == 0 )); then
  ok "sin Consul: $REQUESTS/$REQUESTS peticiones atendidas con las ultimas instancias conocidas"
else
  fail "sin Consul: $errors/$REQUESTS peticiones fallaron"
fi

bad=""
for c in $(docker compose ps -q $(docker compose config --services | grep '^gateway')); do
  docker exec "$c" wget -qO- http://127.0.0.1:8080/actuator/health 2>/dev/null | grep -q '"status":"UP"' || bad+="$c "
done
if [[ -z "$bad" ]]; then ok "el gateway sigue sano sin Consul"; else fail "gateway no sano sin Consul: $bad"; fi

docker compose start consul >/dev/null 2>&1
consul_down=0
t0=$(now_ms); deadline=$((SECONDS + 60)); missing="${SERVICES[*]}"
while [[ -n "$missing" ]] && (( SECONDS < deadline )); do
  pending=""
  for s in $missing; do [[ -n "$(passing_of "$s")" ]] || pending+="$s "; done
  missing=$pending
done
if [[ -z "$missing" ]]; then
  ok "los 7 servicios se registraron de nuevo en $(seconds $(( $(now_ms) - t0 ))) s"
else
  fail "no volvieron a registrarse: $missing"
fi

summary
