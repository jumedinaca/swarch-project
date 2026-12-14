#!/usr/bin/env bash
# =============================================================================
# test-network-segmentation.sh
# =============================================================================
# Pruebas de conectividad para validar el aislamiento de redes en Docker
# Compose (Network Segmentation Pattern — Escenario 3 de seguridad).
#
# Actualizado en el Prototipo 4 (Reliability 3 — Persona 5) con la topología
# de clústeres:
#   - gateway-1/2, auth-1/2, messages-1/2 y network-1/2 (activo-activo)
#   - consul en gateway_net (sin puertos al host)
#   - rabbitmq-1/2/3 + rabbitmq-lb (alias "rabbitmq") en broker_net
#   - messages conectado a redis_net para Cache-Aside (P&S 2)
#   - auth-db-replica y messages-db-replica en sus redes *_db_net
#
# Uso:
#   chmod +x scripts/test-network-segmentation.sh
#   docker compose up --build --wait
#   ./scripts/test-network-segmentation.sh
#
# Prerequisito: todos los contenedores deben estar en estado healthy.
# =============================================================================

set -euo pipefail

# ---------------------------------------------------------------------------
# Configuracion
# ---------------------------------------------------------------------------
COMPOSE="docker compose"
TIMEOUT_S=2        # Timeout para cada prueba de conexion (segundos)
PASS=0
FAIL=0
SKIP=0

# Colores (se desactivan si no hay terminal)
if [ -t 1 ]; then
  RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
  CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'
else
  RED=''; GREEN=''; YELLOW=''; CYAN=''; BOLD=''; NC=''
fi

# ---------------------------------------------------------------------------
# Funcion de conectividad
# ---------------------------------------------------------------------------
# Intenta conexion TCP desde $1 hacia $2:$3 usando la primera herramienta
# disponible en el contenedor (nc, python3, python, node, bash /dev/tcp).
# Retorna: 0 = alcanzable, 1 = bloqueado, 2 = sin herramienta disponible,
#          3 = error ejecutando docker compose exec.

try_connect() {
  local src="$1" host="$2" port="$3"
  local rc=0
  $COMPOSE exec -T "$src" sh -c "
    if command -v nc >/dev/null 2>&1; then
      nc -z -w $TIMEOUT_S \"$host\" \"$port\" 2>/dev/null && exit 10 || exit 11
    elif command -v python3 >/dev/null 2>&1; then
      python3 -c \"import socket; s=socket.create_connection(('$host', $port), timeout=$TIMEOUT_S); s.close()\" 2>/dev/null && exit 10 || exit 11
    elif command -v python >/dev/null 2>&1; then
      python -c \"import socket; s=socket.create_connection(('$host', $port), timeout=$TIMEOUT_S); s.close()\" 2>/dev/null && exit 10 || exit 11
    elif command -v node >/dev/null 2>&1; then
      node -e \"require('net').connect($port,'$host').on('connect',function(){process.exit(0)}).on('error',function(){process.exit(1)});setTimeout(function(){process.exit(1)},${TIMEOUT_S}000)\" 2>/dev/null && exit 10 || exit 11
    elif command -v bash >/dev/null 2>&1; then
      if command -v timeout >/dev/null 2>&1; then
        timeout $TIMEOUT_S bash -c \"exec 3<>/dev/tcp/$host/$port\" 2>/dev/null && exit 10 || exit 11
      else
        bash -c \"exec 3<>/dev/tcp/$host/$port\" 2>/dev/null && exit 10 || exit 11
      fi
    else
      exit 12
    fi
  " >/dev/null 2>&1 || rc=$?
  case "$rc" in
    10) return 0 ;;
    11) return 1 ;;
    12) return 2 ;;
    *)  return 3 ;;
  esac
}

# ---------------------------------------------------------------------------
# Funciones de asercion
# ---------------------------------------------------------------------------

expect_reach() {
  local src="$1" host="$2" port="$3" desc="$4"
  local rc=0
  try_connect "$src" "$host" "$port" || rc=$?
  if [ "$rc" -eq 0 ]; then
    printf "  ${GREEN}✓ PASS${NC}  %s\n" "$desc"
    PASS=$((PASS + 1))
  elif [ "$rc" -eq 2 ]; then
    printf "  ${YELLOW}⊘ SKIP${NC}  %s  (sin herramienta de red en el contenedor)\n" "$desc"
    SKIP=$((SKIP + 1))
  elif [ "$rc" -eq 3 ]; then
    printf "  ${RED}✗ FAIL${NC}  %s  — error ejecutando docker compose exec en %s\n" "$desc" "$src"
    FAIL=$((FAIL + 1))
  else
    printf "  ${RED}✗ FAIL${NC}  %s  — esperado ALCANZABLE, resultado BLOQUEADO\n" "$desc"
    FAIL=$((FAIL + 1))
  fi
}

expect_block() {
  local src="$1" host="$2" port="$3" desc="$4"
  local rc=0
  try_connect "$src" "$host" "$port" || rc=$?
  if [ "$rc" -eq 1 ]; then
    printf "  ${GREEN}✓ PASS${NC}  %s\n" "$desc"
    PASS=$((PASS + 1))
  elif [ "$rc" -eq 2 ]; then
    printf "  ${YELLOW}⊘ SKIP${NC}  %s  (sin herramienta — no se pudo verificar bloqueo)\n" "$desc"
    SKIP=$((SKIP + 1))
  elif [ "$rc" -eq 3 ]; then
    printf "  ${RED}✗ FAIL${NC}  %s  — error ejecutando docker compose exec en %s\n" "$desc" "$src"
    FAIL=$((FAIL + 1))
  else
    printf "  ${RED}✗ FAIL${NC}  %s  — esperado BLOQUEADO, resultado ALCANZABLE\n" "$desc"
    FAIL=$((FAIL + 1))
  fi
}

# ---------------------------------------------------------------------------
# Utilidades estructurales (redes y puertos de un contenedor)
# ---------------------------------------------------------------------------

cid_of() { $COMPOSE ps -q "$1" 2>/dev/null | head -1; }

networks_of() {
  docker inspect -f '{{range $k, $_ := .NetworkSettings.Networks}}{{$k}} {{end}}' "$(cid_of "$1")" 2>/dev/null
}

expect_only_network() { # expect_only_network contenedor red desc
  # Docker Compose prefija las redes con el nombre del proyecto (p. ej.
  # geopicto_gateway_net). Se acepta tanto el nombre exacto como el sufijo.
  local nets n count ok=1
  nets=$(networks_of "$1")
  count=$(printf '%s\n' $nets | grep -c . || true)
  [ "$count" -eq 1 ] || ok=0
  for n in $nets; do
    case "$n" in
      "$2"|*"_$2") ;;
      *) ok=0 ;;
    esac
  done
  if [ "$ok" -eq 1 ]; then
    printf "  ${GREEN}✓ PASS${NC}  %s\n" "$3"
    PASS=$((PASS + 1))
  else
    printf "  ${RED}✗ FAIL${NC}  %s  — redes detectadas: %s\n" "$3" "$nets"
    FAIL=$((FAIL + 1))
  fi
}

expect_no_host_ports() { # expect_no_host_ports contenedor desc
  local ports
  ports=$(docker port "$(cid_of "$1")" 2>/dev/null)
  if [ -z "$ports" ]; then
    printf "  ${GREEN}✓ PASS${NC}  %s\n" "$2"
    PASS=$((PASS + 1))
  else
    printf "  ${RED}✗ FAIL${NC}  %s  — publica: %s\n" "$2" "$ports"
    FAIL=$((FAIL + 1))
  fi
}

# ---------------------------------------------------------------------------
# Verificar que el sistema está levantado
# ---------------------------------------------------------------------------
echo ""
printf "${BOLD}═══════════════════════════════════════════════════════════════${NC}\n"
printf "${BOLD}  Network Segmentation Test Suite — GeoPicto Prototype 4     ${NC}\n"
printf "${BOLD}  Escenario S3: Network Segmentation Pattern (Persona 5)     ${NC}\n"
printf "${BOLD}═══════════════════════════════════════════════════════════════${NC}\n"
echo ""

# Verificar que los contenedores estan corriendo
RUNNING=$($COMPOSE ps --status running --format '{{.Name}}' 2>/dev/null | wc -l)
if [ "$RUNNING" -lt 30 ]; then
  printf "${RED}ERROR:${NC} Solo %d contenedores estan corriendo. Ejecuta primero:\n" "$RUNNING"
  echo "  docker compose up --build --wait"
  exit 1
fi
printf "${CYAN}▸ %d contenedores detectados en ejecucion${NC}\n\n" "$RUNNING"

# ==========================================================================
# PRUEBAS POSITIVAS (debe haber conectividad)
# ==========================================================================
printf "${BOLD}━━━ PRUEBAS POSITIVAS (conectividad esperada) ━━━${NC}\n\n"

# --- edge_net: Reverse Proxy / Frontends → Gateway & Frontends ---
printf "  ${BOLD}edge_net — Reverse Proxy y Frontends${NC}\n"
expect_reach reverse-proxy  gateway-1       8080 "reverse-proxy → gateway-1:8080 (edge_net)"
expect_reach reverse-proxy  gateway-2       8080 "reverse-proxy → gateway-2:8080 (edge_net)"
expect_reach reverse-proxy  frontend        80   "reverse-proxy → frontend:80 (edge_net)"
expect_reach reverse-proxy  profile-web     3000 "reverse-proxy → profile-web:3000 (edge_net)"
expect_reach frontend       gateway-1       8080 "frontend → gateway-1:8080 (edge_net)"
expect_reach frontend       gateway-2       8080 "frontend → gateway-2:8080 (edge_net)"
expect_reach profile-web    gateway-1       8080 "profile-web → gateway-1:8080 (edge_net)"
expect_reach profile-web    gateway-2       8080 "profile-web → gateway-2:8080 (edge_net)"
echo ""

# --- gateway_net: Gateway → Microservicios HTTP / Consul ---
printf "  ${BOLD}gateway_net — Gateway → Microservicios HTTP y Consul${NC}\n"
expect_reach gateway-1 auth-1         8080 "gateway-1 → auth-1:8080 (gateway_net)"
expect_reach gateway-1 auth-2         8080 "gateway-1 → auth-2:8080 (gateway_net)"
expect_reach gateway-1 messages-1     8080 "gateway-1 → messages-1:8080 (gateway_net)"
expect_reach gateway-1 messages-2     8080 "gateway-1 → messages-2:8080 (gateway_net)"
expect_reach gateway-1 network-1      8080 "gateway-1 → network-1:8080 (gateway_net)"
expect_reach gateway-1 network-2      8080 "gateway-1 → network-2:8080 (gateway_net)"
expect_reach gateway-1 profile        8080 "gateway-1 → profile:8080 (gateway_net)"
expect_reach gateway-1 rating         8080 "gateway-1 → rating:8080 (gateway_net)"
expect_reach gateway-1 reputation     8080 "gateway-1 → reputation:8080 (gateway_net)"
expect_reach gateway-1 socket-gateway 8080 "gateway-1 → socket-gateway:8080 (gateway_net)"
expect_reach gateway-2 auth-1         8080 "gateway-2 → auth-1:8080 (gateway_net)"
expect_reach gateway-2 messages-2     8080 "gateway-2 → messages-2:8080 (gateway_net)"
expect_reach gateway-2 network-2      8080 "gateway-2 → network-2:8080 (gateway_net)"
expect_reach gateway-1 consul         8500 "gateway-1 → consul:8500 (Service Discovery)"
expect_reach auth-1    consul         8500 "auth-1 → consul:8500 (auto-registro)"
expect_reach messages-1 consul        8500 "messages-1 → consul:8500 (auto-registro)"
expect_reach socket-gateway consul    8500 "socket-gateway → consul:8500 (auto-registro)"
echo ""

# --- broker_net: Servicios → Cluster RabbitMQ (alias rabbitmq) ---
printf "  ${BOLD}broker_net — Servicios → RabbitMQ (alias del balanceador)${NC}\n"
for svc in auth-1 auth-2 messages-1 messages-2 network-1 network-2 moderation profile rating reputation email socket-gateway; do
  expect_reach "$svc" rabbitmq 5672 "$svc → rabbitmq:5672 (broker_net)"
done
expect_reach rabbitmq-lb rabbitmq-1 5672 "rabbitmq-lb → rabbitmq-1:5672 (broker_net)"
expect_reach rabbitmq-lb rabbitmq-2 5672 "rabbitmq-lb → rabbitmq-2:5672 (broker_net)"
expect_reach rabbitmq-lb rabbitmq-3 5672 "rabbitmq-lb → rabbitmq-3:5672 (broker_net)"
echo ""

# --- redis_net: Clientes autorizados → Redis ---
printf "  ${BOLD}redis_net — Clientes autorizados → Redis${NC}\n"
expect_reach gateway-1      redis 6379 "gateway-1 → redis:6379 (rate-limit/blacklist)"
expect_reach gateway-2      redis 6379 "gateway-2 → redis:6379 (rate-limit/blacklist)"
expect_reach auth-1         redis 6379 "auth-1 → redis:6379 (token blacklist)"
expect_reach auth-2         redis 6379 "auth-2 → redis:6379 (token blacklist)"
expect_reach messages-1     redis 6379 "messages-1 → redis:6379 (Cache-Aside DB 2)"
expect_reach messages-2     redis 6379 "messages-2 → redis:6379 (Cache-Aside DB 2)"
expect_reach socket-gateway redis 6379 "socket-gateway → redis:6379 (tickets/pubsub)"
echo ""

# --- *_db_net: Servicios → Sus propias bases de datos ---
printf "  ${BOLD}*_db_net — Servicios → Sus bases de datos${NC}\n"
expect_reach auth-1       auth-db       5432 "auth-1 → auth-db:5432 (auth_db_net)"
expect_reach auth-2       auth-db       5432 "auth-2 → auth-db:5432 (auth_db_net)"
expect_reach messages-1   messages-db   5432 "messages-1 → messages-db:5432 (messages_db_net)"
expect_reach messages-2   messages-db   5432 "messages-2 → messages-db:5432 (messages_db_net)"
expect_reach moderation   moderation-db 5432 "moderation → moderation-db:5432 (moderation_db_net)"
expect_reach network-1    network-db    27017 "network-1 → network-db:27017 (network_db_net)"
expect_reach network-2    network-db    27017 "network-2 → network-db:27017 (network_db_net)"
expect_reach profile      profile-db    5432 "profile → profile-db:5432 (profile_data_net)"
expect_reach profile      minio         9000 "profile → minio:9000 (profile_data_net)"
expect_reach rating       rating-db     5432 "rating → rating-db:5432 (rating_db_net)"
expect_reach reputation   reputation-db 5432 "reputation → reputation-db:5432 (reputation_db_net)"
expect_reach email        email-db      5432 "email → email-db:5432 (email_data_net)"
expect_reach email        mailpit       1025 "email → mailpit:1025 SMTP (email_data_net)"
echo ""

# ==========================================================================
# PRUEBAS NEGATIVAS (debe estar bloqueado — Lateral Movement Prevention)
# ==========================================================================
printf "${BOLD}━━━ PRUEBAS NEGATIVAS (aislamiento esperado) ━━━${NC}\n\n"

# --- edge_net ✗ Infra: Reverse Proxy y Frontends no deben alcanzar infra/servicios internos ---
printf "  ${BOLD}edge_net ✗ Infraestructura y microservicios internos${NC}\n"
expect_block reverse-proxy auth-1        8080 "reverse-proxy ✗ auth-1:8080 (fuera de gateway_net)"
expect_block reverse-proxy auth-db       5432 "reverse-proxy ✗ auth-db:5432"
expect_block reverse-proxy redis         6379 "reverse-proxy ✗ redis:6379"
expect_block reverse-proxy rabbitmq      5672 "reverse-proxy ✗ rabbitmq:5672"
expect_block reverse-proxy rabbitmq-lb   5672 "reverse-proxy ✗ rabbitmq-lb:5672"
expect_block reverse-proxy rabbitmq-1    5672 "reverse-proxy ✗ rabbitmq-1:5672"
expect_block reverse-proxy consul        8500 "reverse-proxy ✗ consul:8500 (S2: sin exposición)"
expect_block reverse-proxy minio         9000 "reverse-proxy ✗ minio:9000"
expect_block frontend       auth-db      5432 "frontend ✗ auth-db:5432"
expect_block frontend       messages-db  5432 "frontend ✗ messages-db:5432"
expect_block frontend       redis        6379 "frontend ✗ redis:6379"
expect_block frontend       rabbitmq     5672 "frontend ✗ rabbitmq:5672"
expect_block frontend       consul       8500 "frontend ✗ consul:8500"
expect_block frontend       minio        9000 "frontend ✗ minio:9000"
expect_block profile-web    auth-db      5432 "profile-web ✗ auth-db:5432"
expect_block profile-web    redis        6379 "profile-web ✗ redis:6379"
expect_block profile-web    consul       8500 "profile-web ✗ consul:8500"
echo ""

# --- gateway ✗ Bases de datos, workers internos y cluster RabbitMQ ---
printf "  ${BOLD}gateway ✗ Bases de datos, workers no enrutados y broker${NC}\n"
expect_block gateway-1 auth-db       5432 "gateway-1 ✗ auth-db:5432"
expect_block gateway-1 messages-db   5432 "gateway-1 ✗ messages-db:5432"
expect_block gateway-1 profile-db    5432 "gateway-1 ✗ profile-db:5432"
expect_block gateway-1 rating-db     5432 "gateway-1 ✗ rating-db:5432"
expect_block gateway-1 reputation-db 5432 "gateway-1 ✗ reputation-db:5432"
expect_block gateway-1 network-db    27017 "gateway-1 ✗ network-db:27017"
expect_block gateway-1 moderation-db 5432 "gateway-1 ✗ moderation-db:5432"
expect_block gateway-1 email-db      5432 "gateway-1 ✗ email-db:5432"
expect_block gateway-1 moderation    8080 "gateway-1 ✗ moderation:8080 (fuera de gateway_net y broker_net)"
expect_block gateway-1 email         8080 "gateway-1 ✗ email:8080 (fuera de gateway_net y broker_net)"
expect_block gateway-1 rabbitmq      5672 "gateway-1 ✗ rabbitmq:5672 (fuera de broker_net)"
expect_block gateway-1 rabbitmq-lb   5672 "gateway-1 ✗ rabbitmq-lb:5672 (fuera de broker_net)"
expect_block gateway-2 rabbitmq-1    5672 "gateway-2 ✗ rabbitmq-1:5672 (fuera de broker_net)"
echo ""

# --- Servicios no autorizados ✗ Redis (aislamiento de redis_net) ---
printf "  ${BOLD}Servicios no autorizados ✗ Redis (aislamiento de redis_net)${NC}\n"
expect_block network-1 redis 6379 "network-1 ✗ redis:6379"
expect_block network-2 redis 6379 "network-2 ✗ redis:6379"
expect_block profile   redis 6379 "profile ✗ redis:6379"
expect_block rating    redis 6379 "rating ✗ redis:6379"
expect_block reputation redis 6379 "reputation ✗ redis:6379"
expect_block moderation redis 6379 "moderation ✗ redis:6379"
expect_block email     redis 6379 "email ✗ redis:6379"
echo ""

# --- Cross-DB: Servicios no deben alcanzar BDs de otros servicios ---
printf "  ${BOLD}Aislamiento cross-database (cada servicio solo alcanza su BD)${NC}\n"
expect_block auth-1     messages-db  5432 "auth-1 ✗ messages-db:5432"
expect_block auth-1     network-db   27017 "auth-1 ✗ network-db:27017"
expect_block auth-1     profile-db   5432 "auth-1 ✗ profile-db:5432"
expect_block messages-1 auth-db      5432 "messages-1 ✗ auth-db:5432"
expect_block messages-1 profile-db   5432 "messages-1 ✗ profile-db:5432"
expect_block messages-1 rating-db    5432 "messages-1 ✗ rating-db:5432"
expect_block network-1  auth-db      5432 "network-1 ✗ auth-db:5432"
expect_block network-1  messages-db  5432 "network-1 ✗ messages-db:5432"
expect_block profile    auth-db      5432 "profile ✗ auth-db:5432"
expect_block profile    messages-db  5432 "profile ✗ messages-db:5432"
expect_block rating     auth-db      5432 "rating ✗ auth-db:5432"
expect_block reputation auth-db      5432 "reputation ✗ auth-db:5432"
expect_block moderation auth-db      5432 "moderation ✗ auth-db:5432"
expect_block moderation messages-db  5432 "moderation ✗ messages-db:5432"
expect_block email      auth-db      5432 "email ✗ auth-db:5432"
expect_block email      messages-db  5432 "email ✗ messages-db:5432"
echo ""

# --- Infra ✗ Infra: Bases de datos y clúster no se alcanzan entre si ---
printf "  ${BOLD}Aislamiento entre bases de datos e infraestructura de clúster${NC}\n"
expect_block auth-db-primary messages-db-primary 5432 "auth-db-primary ✗ messages-db-primary:5432"
expect_block auth-db-primary profile-db          5432 "auth-db-primary ✗ profile-db:5432"
expect_block messages-db-primary auth-db-primary 5432 "messages-db-primary ✗ auth-db-primary:5432"
expect_block redis          auth-db-primary      5432 "redis ✗ auth-db-primary:5432"
expect_block rabbitmq-1     auth-db-primary      5432 "rabbitmq-1 ✗ auth-db-primary:5432"
expect_block rabbitmq-lb    redis                6379 "rabbitmq-lb ✗ redis:6379"
expect_block consul         auth-db-primary      5432 "consul ✗ auth-db-primary:5432"
expect_block consul         redis                6379 "consul ✗ redis:6379"
expect_block consul         rabbitmq             5672 "consul ✗ rabbitmq:5672"
echo ""

# ==========================================================================
# COMPROBACIONES ESTRUCTURALES (redes y puertos de los nuevos contenedores)
# ==========================================================================
printf "${BOLD}━━━ ESTRUCTURA DE REDES Y EXPOSICIÓN (S2/S3) ━━━${NC}\n\n"

printf "  ${BOLD}Contenedores de P4 en una única red o sin puertos al host${NC}\n"
expect_only_network consul             "gateway_net"    "consul solo en gateway_net (S3)"
expect_only_network rabbitmq-1         "broker_net"     "rabbitmq-1 solo en broker_net (S3)"
expect_only_network rabbitmq-2         "broker_net"     "rabbitmq-2 solo en broker_net (S3)"
expect_only_network rabbitmq-3         "broker_net"     "rabbitmq-3 solo en broker_net (S3)"
expect_only_network rabbitmq-lb        "broker_net"     "rabbitmq-lb solo en broker_net (S3)"
expect_only_network auth-db-replica    "auth_db_net"    "auth-db-replica solo en auth_db_net (S3)"
expect_only_network messages-db-replica "messages_db_net" "messages-db-replica solo en messages_db_net (S3)"
expect_no_host_ports consul            "consul sin puertos al host (S2)"
expect_no_host_ports rabbitmq-1        "rabbitmq-1 sin puertos al host (S2)"
expect_no_host_ports rabbitmq-2        "rabbitmq-2 sin puertos al host (S2)"
expect_no_host_ports rabbitmq-3        "rabbitmq-3 sin puertos al host (S2)"
expect_no_host_ports rabbitmq-lb       "rabbitmq-lb sin puertos al host (S2)"
expect_no_host_ports auth-db-replica   "auth-db-replica sin puertos al host (S2)"
expect_no_host_ports messages-db-replica "messages-db-replica sin puertos al host (S2)"
echo ""

# ==========================================================================
# Resumen
# ==========================================================================
TOTAL=$((PASS + FAIL + SKIP))
echo ""
printf "${BOLD}═══════════════════════════════════════════════════════════════${NC}\n"
printf "${BOLD}  RESULTADO${NC}\n"
printf "${BOLD}═══════════════════════════════════════════════════════════════${NC}\n"
printf "  Total:     %d pruebas\n" "$TOTAL"
printf "  ${GREEN}Pasaron:   %d${NC}\n" "$PASS"
if [ "$FAIL" -gt 0 ]; then
  printf "  ${RED}Fallaron:  %d${NC}\n" "$FAIL"
else
  printf "  Fallaron:  0\n"
fi
if [ "$SKIP" -gt 0 ]; then
  printf "  ${YELLOW}Omitidas:  %d${NC}\n" "$SKIP"
fi
echo ""

if [ "$FAIL" -eq 0 ]; then
  printf "${GREEN}${BOLD}✓ La segmentacion de redes esta correctamente implementada.${NC}\n"
  exit 0
else
  printf "${RED}${BOLD}✗ Se detectaron %d fallo(s) en el aislamiento de redes.${NC}\n" "$FAIL"
  exit 1
fi
