#!/usr/bin/env bash
# =============================================================================
# P4 - Performance & Scalability, Escenario 1: Load Balancer Pattern
# =============================================================================
# Verifica que reverse-proxy (Nginx L7, upstream gateway_cluster) reparte el
# trafico de /api/* entre las replicas del API Gateway y que la caida de una
# replica no produce errores para el cliente.
#
# Fases:
#   1. Topologia   -> las replicas gateway-1/2 estan corriendo y sanas.
#   2. Reparto     -> N peticiones a /api/... se distribuyen entre las replicas
#                     (se lee la replica que atendio cada peticion en el
#                     access log de reverse-proxy: campo upstream=IP:puerto).
#   3. Conmutacion -> se detiene gateway-2 y se envian N peticiones mas: todas
#                     deben responder sin 502/503/504 (las atiende gateway-1).
#   4. Reincorporacion -> se arranca de nuevo gateway-2 y se comprueba que
#                     vuelve a recibir trafico sin reiniciar Nginx.
#
# Uso (con el sistema levantado: docker compose up --build --wait):
#   ./scripts/test-load-balancer.sh            # N=40 peticiones por fase
#   REQUESTS=100 ./scripts/test-load-balancer.sh
#   ./scripts/test-load-balancer.sh --no-failover   # solo fases 1 y 2
#
# Codigo de salida: 0 solo si todas las verificaciones dan OK.
# Requiere: bash, curl, docker compose.
# =============================================================================
set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

BASE_URL="${BASE_URL:-https://localhost}"
REQUESTS="${REQUESTS:-40}"
REPLICAS=(gateway-1 gateway-2)
FAILOVER_VICTIM="gateway-2"
EDGE_NETWORK_SUFFIX="edge_net"
# Cada replica debe recibir al menos este % del trafico en la fase de reparto.
MIN_SHARE_PCT="${MIN_SHARE_PCT:-25}"
# Pausa entre peticiones: mantiene la prueba por debajo del Rate Limiting de
# /nearby (60 de rafaga, 30/s por IP; Escenario 4) para medir solo el balanceo.
PAUSE_S="${PAUSE_S:-0.05}"

DO_FAILOVER=1
[[ "${1:-}" == "--no-failover" ]] && DO_FAILOVER=0

# Identificador unico de esta ejecucion: se agrega como parametro a cada
# peticion para encontrar exactamente estas lineas en el access log.
RUN_ID="lbtest$(date +%s)$RANDOM"
NEARBY_PATH="/api/messages/nearby?lat=4.6371&lng=-74.0834&radius=500"

# -k: certificado autofirmado (la validacion TLS es el Escenario S1).
CURL=(curl -sk --max-time 15 -o /dev/null -w '%{http_code}')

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

# Restaura gateway-2 si el script se interrumpe a mitad de la conmutacion.
victim_stopped=0
cleanup() {
  if (( victim_stopped )); then
    printf '\n%sRestaurando %s...%s\n' "$YELLOW" "$FAILOVER_VICTIM" "$RESET"
    docker compose start "$FAILOVER_VICTIM" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

container_id() { docker compose ps -q "$1" 2>/dev/null; }

# IP de una replica en edge_net (la red por la que la ve reverse-proxy).
edge_ip() {
  local cid
  cid=$(container_id "$1")
  [[ -z "$cid" ]] && return 1
  docker inspect -f '{{range $name, $net := .NetworkSettings.Networks}}{{$name}} {{$net.IPAddress}}{{"\n"}}{{end}}' "$cid" \
    | awk -v s="$EDGE_NETWORK_SUFFIX" '$1 ~ s"$" {print $2}'
}

health_of() {
  local cid
  cid=$(container_id "$1")
  [[ -z "$cid" ]] && { echo "ausente"; return; }
  docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$cid"
}

wait_healthy() { # wait_healthy servicio timeout_s
  local svc=$1 timeout=$2 waited=0
  while (( waited < timeout )); do
    [[ "$(health_of "$svc")" == "healthy" ]] && return 0
    sleep 3; waited=$((waited + 3))
  done
  return 1
}

# Envia N peticiones etiquetadas con la fase; imprime los codigos HTTP.
send_batch() { # send_batch fase n
  local phase=$1 n=$2 i
  for ((i = 1; i <= n; i++)); do
    "${CURL[@]}" "${BASE_URL}${NEARBY_PATH}&lb=${RUN_ID}-${phase}-${i}"
    echo
    sleep "$PAUSE_S"
  done
}

# Lineas del access log de reverse-proxy que pertenecen a una fase.
phase_log() { # phase_log fase
  docker compose logs --no-log-prefix reverse-proxy 2>/dev/null | grep -F "lb=${RUN_ID}-${1}-"
}

# Cuenta cuantas peticiones de la fase atendio la IP indicada. Si hubo
# reintento, upstream= trae "ip1:8080, ip2:8080": cuenta la ULTIMA replica,
# que es la que finalmente respondio.
served_by() { # served_by fase ip
  phase_log "$1" \
    | sed -n 's/.*upstream=\(.*\) urt=.*/\1/p' \
    | awk -F', ' -v ip="$2" '{split($NF, a, ":"); if (a[1] == ip) c++} END {print c + 0}'
}

count_codes() { # count_codes "codigos" regex
  grep -cE "$2" <<<"$1" || true
}

# -----------------------------------------------------------------------------
section "1. Topologia del pool gateway_cluster"
# -----------------------------------------------------------------------------
declare -A IP
for r in "${REPLICAS[@]}"; do
  status=$(health_of "$r")
  ip=$(edge_ip "$r" || true)
  if [[ "$status" == "healthy" && -n "$ip" ]]; then
    IP[$r]=$ip
    ok "$r esta sana (edge_net $ip)"
  else
    fail "$r no esta sana (estado: $status)"
  fi
done

if (( failed > 0 )); then
  printf '\nLevanta el sistema con: docker compose up --build --wait\n'
  exit 1
fi

code=$("${CURL[@]}" "${BASE_URL}${NEARBY_PATH}&lb=${RUN_ID}-warmup-1")
if [[ "$code" =~ ^(2|4)[0-9][0-9]$ && "$code" != "404" ]]; then
  ok "reverse-proxy enruta /api/ hacia el pool (HTTP $code)"
else
  fail "reverse-proxy no enruta /api/ correctamente (HTTP $code)"
fi

# -----------------------------------------------------------------------------
section "2. Reparto de carga ($REQUESTS peticiones a GET /api/messages/nearby)"
# -----------------------------------------------------------------------------
codes=$(send_batch dist "$REQUESTS")
sleep 1  # deja que el log llegue a docker logs

errors=$(count_codes "$codes" '^(000|502|503|504)$')
if (( errors == 0 )); then
  ok "ninguna peticion fallo por el balanceo (sin 000/502/503/504)"
else
  fail "$errors peticiones fallaron (000/502/503/504)"
fi

logged=$(phase_log dist | wc -l | tr -d ' ')
if (( logged < REQUESTS )); then
  fail "solo $logged/$REQUESTS peticiones aparecen en el log de reverse-proxy (revisa log_format con upstream=)"
fi

total_served=0
declare -A SERVED
for r in "${REPLICAS[@]}"; do
  SERVED[$r]=$(served_by dist "${IP[$r]}")
  total_served=$((total_served + SERVED[$r]))
done
for r in "${REPLICAS[@]}"; do
  n=${SERVED[$r]}
  pct=$(( total_served > 0 ? n * 100 / total_served : 0 ))
  if (( pct >= MIN_SHARE_PCT )); then
    ok "$r atendio $n/$total_served peticiones (${pct}%)"
  else
    fail "$r atendio solo $n/$total_served peticiones (${pct}% < ${MIN_SHARE_PCT}%)"
  fi
done

# Peticiones 429 (Rate Limiting) cuentan como atendidas por una replica: el
# balanceo funciono. Se informan para que no se confundan con fallos.
throttled=$(count_codes "$codes" '^429$')
(( throttled > 0 )) && info "$throttled respuestas 429 por Rate Limiting (esperado si PAUSE_S es bajo)"

if (( DO_FAILOVER == 0 )); then
  section "Resumen"
  printf '%d OK, %d FALLA (conmutacion omitida con --no-failover)\n' "$passed" "$failed"
  (( failed == 0 ))
  exit $?
fi

# -----------------------------------------------------------------------------
section "3. Conmutacion: se detiene $FAILOVER_VICTIM"
# -----------------------------------------------------------------------------
docker compose stop "$FAILOVER_VICTIM" >/dev/null 2>&1
victim_stopped=1
info "$FAILOVER_VICTIM detenido; enviando $REQUESTS peticiones de inmediato"

codes=$(send_batch failover "$REQUESTS")
sleep 1

errors=$(count_codes "$codes" '^(000|502|503|504)$')
if (( errors == 0 )); then
  ok "0/$REQUESTS errores con $FAILOVER_VICTIM caido (continuidad del servicio)"
else
  fail "$errors/$REQUESTS peticiones fallaron con $FAILOVER_VICTIM caido"
fi

survivor="gateway-1"
n=$(served_by failover "${IP[$survivor]}")
if (( n >= REQUESTS - errors )); then
  ok "$survivor absorbio el trafico ($n peticiones)"
else
  fail "$survivor atendio solo $n peticiones durante la caida"
fi

retried=$(phase_log failover | grep -c 'upstream=[^ ]*, ' || true)
info "$retried peticiones se reintentaron en otra replica (proxy_next_upstream)"

# -----------------------------------------------------------------------------
section "4. Reincorporacion de $FAILOVER_VICTIM"
# -----------------------------------------------------------------------------
docker compose start "$FAILOVER_VICTIM" >/dev/null 2>&1
if wait_healthy "$FAILOVER_VICTIM" 120; then
  victim_stopped=0
  ok "$FAILOVER_VICTIM volvio a estar sano"
else
  fail "$FAILOVER_VICTIM no volvio a estar sano en 120 s"
fi

# La IP puede cambiar al reiniciar; "resolve" en el upstream la actualiza.
IP[$FAILOVER_VICTIM]=$(edge_ip "$FAILOVER_VICTIM" || true)
sleep 11  # TTL del resolver de Nginx (valid=10s)

send_batch rejoin "$REQUESTS" >/dev/null
sleep 1
n=$(served_by rejoin "${IP[$FAILOVER_VICTIM]}")
if (( n > 0 )); then
  ok "$FAILOVER_VICTIM recibe trafico otra vez ($n/$REQUESTS) sin reiniciar Nginx"
else
  fail "$FAILOVER_VICTIM no recibio trafico tras reincorporarse"
fi

# -----------------------------------------------------------------------------
section "Resumen"
# -----------------------------------------------------------------------------
printf '%d OK, %d FALLA\n' "$passed" "$failed"
(( failed == 0 ))
