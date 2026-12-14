#!/usr/bin/env bash
# =============================================================================
# P4 - Reliability, Escenario 3: Cluster Pattern (Activo-Activo + RabbitMQ)
# =============================================================================
# Verifica el Clúster Activo-Activo de aplicación y el clúster RabbitMQ de 3
# nodos con Quorum Queues, incluyendo la caída simultánea de un nodo de cómputo
# (messages-2) y uno del broker (rabbitmq-2).
#
# Fases:
#   1. Clúster RabbitMQ -> 3 nodos activos, sin particiones, colas quorum,
#                          rabbitmq-lb repartiendo por broker_net (alias
#                          "rabbitmq") y aislamiento de los nodos (S3).
#   2. Clúster de aplicación -> gateway-1/2, auth-1/2, messages-1/2 y
#                          network-1/2 sanos y registrados en Consul; trafico
#                          repartido entre las réplicas de auth.
#   3. Caída simultánea  -> "docker kill rabbitmq-2" (abrupta) +
#                          "docker stop messages-2" (ordenada) con tráfico
#                          continuo; se comprueba 0 errores, 2/3 nodos Raft,
#                          failover de HAProxy y reconexión de los consumidores
#                          de larga duración (profile, rating, reputation y
#                          socket-gateway) al nodo vivo.
#   4. Continuidad       -> creación de un mensaje y publicación/moderación
#                          end-to-end con el broker degradado y una sola réplica
#                          de messages.
#   5. Recuperación      -> rabbitmq-2 vuelve al clúster (3 nodos) y messages-2
#                          se re-registra en Consul y recibe tráfico otra vez.
#
# Uso (con el sistema levantado: docker compose up --build --wait):
#   ./scripts/test-cluster.sh
#   REQUESTS=80 CLIENTS=4 ./scripts/test-cluster.sh
#
# Código de salida: 0 solo si todas las verificaciones dan OK.
# Requiere: bash, curl, docker compose.
# =============================================================================
set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

BASE_URL="${BASE_URL:-https://localhost}"
REQUESTS="${REQUESTS:-40}"
CLIENTS="${CLIENTS:-3}"
# Pausa por cliente: mantiene el tráfico por debajo del Rate Limiting de
# /nearby (60 de ráfaga, 30/s por IP) para medir disponibilidad, no throttling.
PAUSE_S="${PAUSE_S:-0.1}"
# Ventana máxima para que desaparezcan los errores tras la caída.
MAX_WINDOW_S="${MAX_WINDOW_S:-15}"

APP_REPLICAS=(gateway-1 gateway-2 auth-1 auth-2 messages-1 messages-2 network-1 network-2)
RABBIT_NODES=(rabbitmq-1 rabbitmq-2 rabbitmq-3)
FAILOVER_RABBIT="rabbitmq-2"
FAILOVER_MESSAGES="messages-2"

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
# Solo 8 caracteres hexadecimales: una corrida larga de dígitos (>9) activaría
# la regla DOXXING del moderador (patrón de celular colombiano) y el mensaje
# legítimo de prueba se bloquearía.
RUN_ID="cl$(date +%s%N | md5sum | cut -c1-8)"
TOKEN=""
traffic_pids=()
failover_active=0

cleanup() {
  touch "$TMP/stop" 2>/dev/null || true
  local p
  for p in "${traffic_pids[@]:-}"; do kill "$p" 2>/dev/null || true; done
  if (( failover_active )); then
    printf '\n%sRestaurando %s y %s...%s\n' "$YELLOW" "$FAILOVER_RABBIT" "$FAILOVER_MESSAGES" "$RESET"
    docker compose start "$FAILOVER_RABBIT" "$FAILOVER_MESSAGES" >/dev/null 2>&1 || true
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT

# -----------------------------------------------------------------------------
# Utilidades de contenedores / salud
# -----------------------------------------------------------------------------
# -a: los contenedores detenidos (p. ej. messages-2 tras el failover) también
# deben resolver su CID para poder inspeccionar su estado.
cid_of() { docker compose ps -q -a "$1" 2>/dev/null | head -1; }

state_of() {
  local cid
  cid=$(cid_of "$1")
  [[ -z "$cid" ]] && { echo "ausente"; return; }
  docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$cid"
}

wait_healthy() { # wait_healthy servicio timeout_s
  local svc=$1 timeout=$2 waited=0
  while (( waited < timeout )); do
    [[ "$(state_of "$svc")" == "healthy" ]] && return 0
    sleep 3; waited=$((waited + 3))
  done
  return 1
}

# Conexión TCP desde un contenedor (igual que test-network-segmentation.sh).
try_connect() {
  local src="$1" host="$2" port="$3" rc=0
  docker compose exec -T "$src" sh -c "
    if command -v nc >/dev/null 2>&1; then
      nc -z -w 2 \"$host\" \"$port\" 2>/dev/null && exit 10 || exit 11
    elif command -v python3 >/dev/null 2>&1; then
      python3 -c \"import socket; s=socket.create_connection(('$host', $port), timeout=2); s.close()\" 2>/dev/null && exit 10 || exit 11
    elif command -v bash >/dev/null 2>&1; then
      timeout 2 bash -c \"exec 3<>/dev/tcp/$host/$port\" 2>/dev/null && exit 10 || exit 11
    else
      exit 12
    fi
  " >/dev/null 2>&1 || rc=$?
  case "$rc" in
    10) return 0 ;;
    11) return 1 ;;
    *)  return 2 ;;
  esac
}

expect_reach() {
  local desc="$4" rc=0
  try_connect "$1" "$2" "$3" || rc=$?
  if (( rc == 0 )); then ok "$desc"; else fail "$desc (esperado alcanzable, rc=$rc)"; fi
}

expect_block() {
  local desc="$4" rc=0
  try_connect "$1" "$2" "$3" || rc=$?
  if (( rc == 1 )); then ok "$desc"; else fail "$desc (esperado bloqueado, rc=$rc)"; fi
}

# -----------------------------------------------------------------------------
# RabbitMQ: estado del cluster, colas y balanceador
# -----------------------------------------------------------------------------
rabbit_json() {
  docker compose exec -T rabbitmq-1 rabbitmqctl cluster_status --formatter json 2>/dev/null
}

running_nodes() {
  rabbit_json | sed -n 's/.*"running_nodes":\[\([^]]*\)\].*/\1/p' \
    | tr ',' '\n' | tr -d '"' | grep -oE 'rabbit@rabbitmq-[0-9]' || true
}

running_node_count() { running_nodes | wc -l | tr -d ' '; }

partitions_present() {
  # cluster_status --formatter json devuelve "partitions":{} cuando el clúster
  # está sano (o una lista de nodos cuando hay una partición de red).
  ! rabbit_json | grep -Eq '"partitions" *: *(\{\}|\[\])'
}

wait_running_nodes() { # wait_running_nodes n timeout_s
  local want=$1 deadline=$((SECONDS + $2))
  while (( SECONDS < deadline )); do
    [[ "$(running_node_count)" == "$want" ]] && return 0
    sleep 1
  done
  return 1
}

queue_table() { docker compose exec -T rabbitmq-1 rabbitmqctl --no-table-headers -q -p geopicto list_queues name type leader 2>/dev/null; }

quorum_queue_count() { queue_table | awk '$2 == "quorum" { c++ } END { print c + 0 }'; }
classic_queue_count() { queue_table | awk '$2 != "quorum" { c++ } END { print c + 0 }'; }
queue_leaders_down() { queue_table | awk -v n="rabbit@$FAILOVER_RABBIT" '$3 == n { c++ } END { print c + 0 }'; }

haproxy_stats() {
  docker compose exec -T rabbitmq-lb sh -c "wget -qO- 'http://127.0.0.1:8404/stats;csv'" 2>/dev/null
}

haproxy_status() { # haproxy_status rabbitmq-N -> UP|DOWN|...
  haproxy_stats | awk -F, -v n="$1" '$1 == "rabbitmq_nodes" && $2 == n { print $18 }'
}

wait_haproxy() { # wait_haproxy nodo estado timeout_s
  local node=$1 want=$2 deadline=$((SECONDS + $3))
  while (( SECONDS < deadline )); do
    [[ "$(haproxy_status "$node")" == "$want" ]] && return 0
    sleep 0.5
  done
  return 1
}

# -----------------------------------------------------------------------------
# Consul
# -----------------------------------------------------------------------------
consul_get() { docker compose exec -T consul curl -s "http://127.0.0.1:8500$1" 2>/dev/null; }

instances_of() {
  consul_get "/v1/agent/services" | grep -oE "\"ID\": ?\"$1-[0-9a-f]{12}\"" | grep -oE "$1-[0-9a-f]{12}"
}

status_of() { consul_get "/v1/agent/health/service/id/$1?format=text" | grep -oE '^(passing|warning|critical)'; }

passing_of() {
  local id
  for id in $(instances_of "$1"); do
    [[ "$(status_of "$id")" == passing ]] && echo "$id"
  done
}

wait_service_passing() { # wait_service_passing servicio timeout_s
  local deadline=$((SECONDS + $2))
  while (( SECONDS < deadline )); do
    [[ -n "$(passing_of "$1")" ]] && return 0
    sleep 2
  done
  return 1
}

# -----------------------------------------------------------------------------
# Tráfico HTTP
# -----------------------------------------------------------------------------
now_ms() { date +%s%3N; }

code_of() { # code_of METODO ruta [json]
  "${CURL[@]}" -o /dev/null -w '%{http_code}' -X "$1" -H "Authorization: Bearer $TOKEN" \
    ${3:+-H 'Content-Type: application/json' -d "$3"} "${BASE_URL}$2"
}

start_traffic() { # start_traffic etiqueta ruta-base
  local label=$1 path=$2 sep='?' w
  [[ "$path" == *\?* ]] && sep='&'
  for ((w = 1; w <= CLIENTS; w++)); do
    (
      while [[ ! -e "$TMP/stop" ]]; do
        t=$(now_ms); c=$(code_of GET "${path}${sep}ct=${RUN_ID}-${label}")
        printf '%s %s %s\n' "$t" "$(now_ms)" "$c"
        sleep "$PAUSE_S"
      done
    ) >"$TMP/${label}.${w}" &
    traffic_pids+=($!)
  done
}

stop_traffic() { # stop_traffic etiqueta
  touch "$TMP/stop"
  wait "${traffic_pids[@]}" 2>/dev/null
  traffic_pids=()
  rm -f "$TMP/stop"
  cat "$TMP/$1".* >"$TMP/$1"
}

# 5xx y 000 son fallos; 429 es el Rate Limiting funcionando (no un fallo).
count_failures() { awk '$3 ~ /^(000|5[0-9][0-9])$/ { c++ } END { print c + 0 }' "$1"; }
count_total() { wc -l <"$1" | tr -d ' '; }

printf '%sReliability 3 - Cluster Pattern (Activo-Activo + RabbitMQ quorum)%s\n' "$BOLD" "$RESET"

# =============================================================================
section "1. Clúster RabbitMQ de 3 nodos"
# =============================================================================
for n in "${RABBIT_NODES[@]}"; do
  if [[ "$(state_of "$n")" == "healthy" ]]; then
    ok "$n está sano"
  else
    fail "$n no está sano ($(state_of "$n"))"
  fi
done
if [[ "$(state_of rabbitmq-lb)" == "healthy" ]]; then
  ok "rabbitmq-lb está sano"
else
  fail "rabbitmq-lb no está sano ($(state_of rabbitmq-lb))"
fi
(( failed > 0 )) && { printf '\nLevanta el sistema con: docker compose up --build --wait\n'; summary; exit 1; }

if wait_running_nodes 3 30; then
  ok "3 nodos activos en el clúster: $(running_nodes | sort | xargs)"
else
  fail "solo $(running_node_count)/3 nodos activos: $(running_nodes | sort | xargs)"
fi
if partitions_present; then
  fail "el clúster reporta particiones de red"
else
  ok "sin particiones de red (Raft saludable)"
fi

quorum=$(quorum_queue_count)
classic=$(classic_queue_count)
if (( quorum > 0 && classic == 0 )); then
  ok "todas las colas son quorum ($quorum colas replicadas)"
else
  fail "colas quorum=$quorum, no-quorum=$classic (default_queue_type=quorum)"
fi

for n in "${RABBIT_NODES[@]}"; do
  ports=$(docker port "$(cid_of "$n")" 2>/dev/null)
  # Compose prefija las redes con el proyecto (geopicto_broker_net).
  nets=$(docker inspect -f '{{range $k, $_ := .NetworkSettings.Networks}}{{$k}} {{end}}' "$(cid_of "$n")" 2>/dev/null)
  only_broker=1
  for net in $nets; do
    case "$net" in
      broker_net|*_broker_net) ;;
      *) only_broker=0 ;;
    esac
  done
  if [[ -z "$ports" && "$only_broker" == 1 && -n "$nets" ]]; then
    ok "$n sin puertos al host y solo en broker_net (S2/S3)"
  else
    fail "$n expuesto: ports='$ports' nets='$nets'"
  fi
done
if [[ -z "$(docker port "$(cid_of rabbitmq-lb)" 2>/dev/null)" ]]; then
  ok "rabbitmq-lb sin puertos al host (S2)"
else
  fail "rabbitmq-lb publica puertos: $(docker port "$(cid_of rabbitmq-lb)")"
fi

# HAProxy alcanza los 3 nodos y los 9 servicios ven el alias "rabbitmq".
for n in "${RABBIT_NODES[@]}"; do
  expect_reach rabbitmq-lb "$n" 5672 "rabbitmq-lb → $n:5672 (broker_net)"
done
expect_reach auth-1 rabbitmq-lb 5672 "auth-1 → rabbitmq-lb:5672 (broker_net)"
expect_reach messages-1 rabbitmq 5672 "messages-1 → rabbitmq:5672 (alias del balanceador)"
expect_reach socket-gateway rabbitmq 5672 "socket-gateway → rabbitmq:5672 (alias del balanceador)"

# Aislamiento del clúster frente al borde y a Redis (S3).
expect_block reverse-proxy rabbitmq-lb 5672 "reverse-proxy ✗ rabbitmq-lb:5672 (fuera de broker_net)"
expect_block reverse-proxy rabbitmq-1 5672 "reverse-proxy ✗ rabbitmq-1:5672 (fuera de broker_net)"
expect_block gateway-1 rabbitmq-lb 5672 "gateway-1 ✗ rabbitmq-lb:5672 (fuera de broker_net)"
expect_block rabbitmq-1 redis 6379 "rabbitmq-1 ✗ redis:6379 (broker_net ✗ redis_net)"

# =============================================================================
section "2. Clúster Activo-Activo de aplicación"
# =============================================================================
for r in "${APP_REPLICAS[@]}"; do
  if [[ "$(state_of "$r")" == "healthy" ]]; then
    ok "$r está sana"
  else
    fail "$r no está sana ($(state_of "$r"))"
  fi
done

for svc in auth messages network; do
  n=$(passing_of "$svc" | wc -l | tr -d ' ')
  if (( n >= 2 )); then
    ok "$svc: $n instancias passing en Consul ($(passing_of "$svc" | xargs))"
  else
    fail "$svc: solo $n instancia(s) passing (se esperaban 2)"
  fi
done
if [[ -z "$(instances_of gateway)" ]]; then
  ok "gateway no se registra en Consul (lo alcanza Nginx por su upstream)"
else
  fail "gateway aparece en Consul y no debería"
fi

# El usuario de prueba permite tráfico autenticado hacia auth.
user="cl_$(date +%s)"
TOKEN=$("${CURL[@]}" -X POST -H 'Content-Type: application/json' \
  -d "{\"username\":\"$user\",\"email\":\"$user@example.com\",\"password\":\"secreto123\"}" \
  "${BASE_URL}/api/auth/register" | grep -oE '"(accessToken|access_token|token)": ?"[^"]+"' | head -1 | sed -E 's/.*"([^"]+)"$/\1/')
if [[ -z "$TOKEN" ]]; then
  fail "no se pudo registrar un usuario de prueba en /api/auth/register"
  summary; exit 1
fi

sleep 6  # caché de instancias del gateway (5 s)
for ((i = 1; i <= REQUESTS; i++)); do
  code_of GET "/api/auth/profile?ct=${RUN_ID}-spread"; echo
done >"$TMP/spread_codes"
errors=$(awk '$1 !~ /^2/' "$TMP/spread_codes" | wc -l | tr -d ' ')
a=$(docker logs "$(cid_of auth-1)" 2>&1 | grep -c "ct=${RUN_ID}-spread" || true)
b=$(docker logs "$(cid_of auth-2)" 2>&1 | grep -c "ct=${RUN_ID}-spread" || true)
if (( errors == 0 && a > 0 && b > 0 )); then
  ok "$REQUESTS peticiones repartidas entre auth-1 ($a) y auth-2 ($b), sin errores"
else
  fail "reparto auth: $a y $b peticiones, $errors errores"
fi

# =============================================================================
section "3. Caída simultánea de $FAILOVER_RABBIT y $FAILOVER_MESSAGES"
# =============================================================================
start_traffic auth "/api/auth/profile"
start_traffic messages "/api/messages/nearby?lat=4.6371&lng=-74.0834&radius=500"
sleep 2

failover_active=1
info "kill $FAILOVER_RABBIT (abrupta) + stop $FAILOVER_MESSAGES (ordenada) con tráfico continuo"
t0=$(now_ms)
# Se opera sobre el CID con docker directamente: "docker compose stop" bloquea
# las demas llamadas a compose del proyecto mientras espera el apagado, lo que
# impide observar el estado del contenedor desde el bucle de espera.
rabbit_cid=$(cid_of "$FAILOVER_RABBIT")
messages_cid=$(cid_of "$FAILOVER_MESSAGES")
docker kill "$rabbit_cid" >/dev/null 2>&1
docker stop -t 30 "$messages_cid" >/dev/null 2>&1 &

if wait_haproxy "$FAILOVER_RABBIT" DOWN 30; then
  ok "HAProxy marcó $FAILOVER_RABBIT como DOWN en $(( ($(now_ms) - t0) / 1000 )) s"
else
  fail "HAProxy no marcó $FAILOVER_RABBIT como DOWN en 30 s"
fi

stop_wait=0
while [[ "$(docker inspect -f '{{.State.Status}}' "$messages_cid" 2>/dev/null)" != "exited" ]] && (( stop_wait < 40 )); do
  sleep 1; stop_wait=$((stop_wait + 1))
done
if [[ "$(docker inspect -f '{{.State.Status}}' "$messages_cid" 2>/dev/null)" == "exited" ]]; then
  ok "$FAILOVER_MESSAGES se detuvo de forma ordenada"
else
  fail "$FAILOVER_MESSAGES no se detuvo en 40 s"
fi

# Deja correr el resto de la ventana de detección con tráfico.
while (( ($(now_ms) - t0) < MAX_WINDOW_S * 1000 )); do sleep 0.5; done
stop_traffic auth
stop_traffic messages

for label in auth messages; do
  total=$(count_total "$TMP/$label")
  errors=$(count_failures "$TMP/$label")
  if (( errors == 0 )); then
    ok "$label: 0/$total peticiones fallaron durante la caída simulada"
  else
    fail "$label: $errors/$total peticiones fallaron durante la caída simulada"
  fi
done

if [[ "$(running_node_count)" == "2" ]]; then
  ok "el clúster RabbitMQ conserva 2/3 nodos activos: $(running_nodes | sort | xargs)"
else
  fail "el clúster RabbitMQ quedó con $(running_node_count) nodos activos"
fi
if partitions_present; then
  fail "el clúster reporta particiones tras la caída"
else
  ok "sin particiones tras la caída (quórum Raft 2/3)"
fi

if [[ "$(haproxy_status rabbitmq-1)" == "UP" && "$(haproxy_status rabbitmq-3)" == "UP" ]]; then
  ok "HAProxy mantiene rabbitmq-1 y rabbitmq-3 UP"
else
  fail "HAProxy no mantiene los nodos vivos: 1=$(haproxy_status rabbitmq-1) 3=$(haproxy_status rabbitmq-3)"
fi

leaders_down=$(queue_leaders_down)
if (( leaders_down == 0 )); then
  ok "ninguna cola quorum conserva un líder en el nodo caído (re-elección Raft)"
else
  fail "$leaders_down cola(s) siguen con líder en $FAILOVER_RABBIT"
fi

if [[ -n "$(passing_of messages)" ]]; then
  ok "messages sigue con $(( $(passing_of messages | wc -l) )) instancia(s) passing"
else
  fail "messages no tiene instancias passing tras la caída"
fi

# Los consumidores de larga duración que estaban conectados a rabbitmq-2 deben
# reconectar solos al nodo vivo. Se espera a que su healthcheck HTTP vuelva a
# pasar y Consul los marque "passing"; si un servicio se queda con el canal
# cerrado, aquí se detecta (reputation era el caso real en esta prueba).
for svc in profile rating reputation socket-gateway; do
  if wait_service_passing "$svc" 45; then
    ok "$svc reconectó su consumidor al broker tras la caída (Consul passing)"
  else
    fail "$svc no volvió a estar passing en Consul tras la caída"
  fi
done

# =============================================================================
section "4. Continuidad de publicaciones y moderación"
# =============================================================================
created=$("${CURL[@]}" -X POST -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d "{\"content\":\"cluster test $RUN_ID\",\"latitude\":4.6371,\"longitude\":-74.0834}" \
  -w $'\n%{http_code}' "${BASE_URL}/api/messages")
body=${created%$'\n'*}; code=${created##*$'\n'}
mid=$(grep -oE '"id":"[^"]+"' <<<"$body" | head -1 | sed -E 's/.*"([^"]+)"$/\1/')
if [[ "$code" == "201" && -n "$mid" ]]; then
  ok "POST /api/messages aceptado con el broker degradado (HTTP $code)"
else
  fail "POST /api/messages falló con el broker degradado (HTTP $code)"
fi

found=0
for _ in $(seq 1 25); do
  nearby=$("${CURL[@]}" "${BASE_URL}/api/messages/nearby?lat=4.6371&lng=-74.0834&radius=500")
  grep -q "$mid" <<<"$nearby" && { found=1; break; }
  sleep 1
done
if (( found )); then
  ok "el mensaje se publicó y quedó visible (publicación + moderación vía quorum)"
else
  fail "el mensaje no apareció en /nearby en 25 s"
fi

if [[ -n "$mid" ]]; then
  code_of DELETE "/api/messages/$mid" >/dev/null
fi

# =============================================================================
section "5. Recuperación del clúster"
# =============================================================================
docker compose start "$FAILOVER_RABBIT" "$FAILOVER_MESSAGES" >/dev/null 2>&1
if wait_healthy "$FAILOVER_RABBIT" 120; then
  ok "$FAILOVER_RABBIT volvió a estar sano"
else
  fail "$FAILOVER_RABBIT no volvió a estar sano en 120 s"
fi
if wait_healthy "$FAILOVER_MESSAGES" 120; then
  ok "$FAILOVER_MESSAGES volvió a estar sano"
else
  fail "$FAILOVER_MESSAGES no volvió a estar sano en 120 s"
fi

if wait_running_nodes 3 90; then
  ok "el clúster RabbitMQ volvió a 3 nodos activos"
else
  fail "el clúster RabbitMQ no volvió a 3 nodos ($(running_node_count))"
fi
# El ID en Consul es "<servicio>-<hostname>"; el hostname del contenedor es el
# prefijo de su ID. Se espera explícitamente a ESA instancia (no a cualquiera).
messages2_id="messages-$(docker inspect -f '{{.Config.Hostname}}' "$messages_cid" 2>/dev/null)"
deadline=$((SECONDS + 90))
while [[ "$(status_of "$messages2_id")" != "passing" ]] && (( SECONDS < deadline )); do
  sleep 2
done
if [[ "$(status_of "$messages2_id")" == "passing" ]]; then
  ok "$FAILOVER_MESSAGES se registró de nuevo en Consul ($messages2_id passing)"
else
  fail "$FAILOVER_MESSAGES no volvió a pasar a passing en 90 s ($messages2_id)"
fi
n=$(passing_of messages | wc -l | tr -d ' ')
if (( n == 2 )); then
  ok "messages volvió a tener 2 instancias passing en Consul"
else
  fail "messages tiene $n instancia(s) passing (se esperaban 2)"
fi

failover_active=0
sleep 6  # caché de instancias del gateway
for ((i = 1; i <= REQUESTS; i++)); do
  code_of GET "/api/messages/nearby?lat=4.6371&lng=-74.0834&radius=500&ct=${RUN_ID}-rejoin"; echo
done >"$TMP/rejoin_codes"
errors=$(awk '$1 !~ /^[23]/ && $1 != 429' "$TMP/rejoin_codes" | wc -l | tr -d ' ')
if (( errors == 0 )); then
  ok "tras la recuperación: $REQUESTS/$REQUESTS peticiones atendidas sin errores"
else
  fail "tras la recuperación: $errors/$REQUESTS peticiones fallaron"
fi

summary
