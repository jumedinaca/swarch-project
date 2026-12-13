#!/usr/bin/env bash
# =============================================================================
# P4 - Reliability, Escenario 1: Replication Pattern (Hot Spare)
# =============================================================================
# Suite automatizada de verificacion de PostgreSQL 18 Streaming Replication
# para los dos almacenes relacionales criticos de GeoPicto:
#   - auth-db     (auth-db-primary     -> auth-db-replica,     PostgreSQL 18)
#   - messages-db (messages-db-primary -> messages-db-replica, PostGIS 18-3.6)
#
# Fases de verificacion:
#   1. Salud, roles (Primary vs Hot Standby), standby.signal, rechazo de
#      escrituras en replicas y aislamiento de puertos al host (Seguridad S2).
#   2. Estado 'streaming' en pg_stat_replication, slots fisicos activos y
#      lag WAL (0 bytes en reposo).
#   3. Replicacion en vivo Primario -> Hot Spare (insercion relacional en auth
#      e insercion geoespacial PostGIS GEOGRAPHY(Point, 4326) + ST_DWithin en
#      messages) midiendo tiempo de convergencia y paridad de LSN.
#   4. Failover y promocion de Hot Spare (`pg_ctl promote`) ante caida del
#      primario: verifica 0 perdida de datos (RPO = 0 para WAL replicado),
#      transicion pg_is_in_recovery() t -> f, tiempo de promocion y escritura
#      efectiva sobre el nuevo primario promovido.
#   5. Re-sincronizacion automatica y restauracion limpia del cluster para
#      dejar ambos pares en estado 'healthy' y 'streaming'.
#
# Uso:
#   docker compose up -d --wait
#   ./scripts/test-replication.sh [--promote-target both|messages|auth] [--skip-promote]
# =============================================================================
set -uo pipefail

# Evitar conversion automatica de rutas POSIX (/var/lib/...) en Git Bash (Windows).
export MSYS_NO_PATHCONV=1
export MSYS2_ARG_CONV_EXCL="*"

cd "$(dirname "$0")/.." || exit 1

COMPOSE="docker compose"
PROMOTE_TARGET="both"
SKIP_PROMOTE=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --promote-target)
      PROMOTE_TARGET="$2"; shift 2 ;;
    --skip-promote)
      SKIP_PROMOTE=1; shift ;;
    --help|-h)
      sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *)
      echo "Error: opcion desconocida '$1'" >&2
      exit 1 ;;
  esac
done

if [[ -t 1 ]]; then
  RED=$'\e[31m'; GREEN=$'\e[32m'; YELLOW=$'\e[33m'; CYAN=$'\e[36m'
  BOLD=$'\e[1m'; DIM=$'\e[2m'; RESET=$'\e[0m'
else
  RED=""; GREEN=""; YELLOW=""; CYAN=""; BOLD=""; DIM=""; RESET=""
fi

PASS=0
FAIL=0

ok()      { PASS=$((PASS + 1)); printf '  %s✓ PASS%s  %s\n' "$GREEN" "$RESET" "$1"; }
fail()    { FAIL=$((FAIL + 1)); printf '  %s✗ FAIL%s  %s%s\n' "$RED" "$RESET" "$1" "${2:+ — $2}"; }
info()    { printf '  %sℹ%s       %s%s%s\n' "$CYAN" "$RESET" "$DIM" "$1" "$RESET"; }
section() { printf '\n%s== %s ==%s\n' "$BOLD" "$1" "$RESET"; }

now_ms() {
  if command -v node >/dev/null 2>&1; then
    node -e 'process.stdout.write(String(Date.now()))'
  elif command -v python3 >/dev/null 2>&1; then
    python3 -c 'import time; print(int(time.time()*1000), end="")'
  else
    echo $(( $(date +%s) * 1000 ))
  fi
}

# Estado para restauracion segura ante interrupcion (Ctrl+C o error).
DIRTY_PROMOTED_PAIRS=()
STOPPED_PRIMARIES=()
PROBE_TABLES_CREATED=()

psql_exec() {
  local svc="$1" db="$2" sql="$3"
  $COMPOSE exec -T "$svc" sh -c "PGPASSWORD=\"\$POSTGRES_PASSWORD\" psql -v ON_ERROR_STOP=1 -U postgres -d \"$db\" -tAc \"$sql\"" 2>/dev/null | tr -d '\r'
}

wait_healthy() {
  local svc="$1" max_s="${2:-45}"
  local elapsed=0
  while (( elapsed < max_s )); do
    local st
    st=$($COMPOSE ps --format '{{.Health}}' "$svc" 2>/dev/null | tr -d '\r' | head -n1)
    if [[ "$st" == "healthy" ]]; then
      return 0
    fi
    sleep 1
    elapsed=$((elapsed + 1))
  done
  return 1
}

wait_streaming() {
  local primary="$1" db="$2" replica_name="$3" max_s="${4:-30}"
  local elapsed=0
  while (( elapsed < max_s )); do
    local st
    st=$(psql_exec "$primary" "$db" "SELECT state FROM pg_stat_replication WHERE application_name = '${replica_name}' LIMIT 1;" || true)
    if [[ "$st" == "streaming" ]]; then
      return 0
    fi
    sleep 1
    elapsed=$((elapsed + 1))
  done
  return 1
}

resync_pair() {
  local primary="$1" replica="$2" db="$3"
  info "Restaurando par ${primary} -> ${replica} a estado Hot Spare streaming..."
  $COMPOSE start "$primary" >/dev/null 2>&1 || true
  wait_healthy "$primary" 45 || true
  psql_exec "$primary" "$db" "DROP TABLE IF EXISTS public._p4_replication_probe;" >/dev/null 2>&1 || true

  $COMPOSE stop "$replica" >/dev/null 2>&1 || true
  $COMPOSE run --rm --no-deps --entrypoint /bin/sh "$replica" -c \
    'rm -rf "${PGDATA:?}"/* "${PGDATA}"/.[!.]* "${PGDATA}"/..?* 2>/dev/null || true' >/dev/null 2>&1 || true
  $COMPOSE up -d --no-deps "$replica" >/dev/null 2>&1 || true
  wait_healthy "$replica" 60 || true
  wait_streaming "$primary" "$db" "$replica" 30 || true
}

cleanup() {
  local entry primary replica db
  if (( ${#STOPPED_PRIMARIES[@]} > 0 )); then
    for entry in "${STOPPED_PRIMARIES[@]}"; do
      IFS=':' read -r primary db <<< "$entry"
      $COMPOSE start "$primary" >/dev/null 2>&1 || true
      wait_healthy "$primary" 45 || true
    done
  fi
  if (( ${#DIRTY_PROMOTED_PAIRS[@]} > 0 )); then
    for entry in "${DIRTY_PROMOTED_PAIRS[@]}"; do
      IFS=':' read -r primary replica db <<< "$entry"
      resync_pair "$primary" "$replica" "$db"
    done
  fi
  if (( ${#PROBE_TABLES_CREATED[@]} > 0 )); then
    for entry in "${PROBE_TABLES_CREATED[@]}"; do
      IFS=':' read -r primary db <<< "$entry"
      psql_exec "$primary" "$db" "DROP TABLE IF EXISTS public._p4_replication_probe;" >/dev/null 2>&1 || true
    done
  fi
}
trap cleanup EXIT

printf '%s=============================================================================%s\n' "$BOLD$CYAN" "$RESET"
printf '%s GeoPicto P4 — Verificacion de Replicacion (Rel 1: Hot Spare Pattern)%s\n' "$BOLD$CYAN" "$RESET"
printf '%s=============================================================================%s\n' "$BOLD$CYAN" "$RESET"

# =============================================================================
# FASE 1: Salud, Roles, standby.signal, Solo-Lectura y Aislamiento de Puertos
# =============================================================================
section "1. Salud de contenedores, roles Primary/Hot Spare y aislamiento (S2)"

for item in \
  "auth-db-primary:auth:f:primary:auth_db_net" \
  "auth-db-replica:auth:t:replica:auth_db_net" \
  "messages-db-primary:messages:f:primary:messages_db_net" \
  "messages-db-replica:messages:t:replica:messages_db_net"; do
  IFS=':' read -r svc db expected_rec role expected_net <<< "$item"

  if wait_healthy "$svc" 30; then
    ok "${svc} en ejecucion y con estado Docker 'healthy'"
  else
    fail "${svc} en estado 'healthy'" "no alcanzo healthy en 30s"
  fi

  cid=$($COMPOSE ps -q "$svc" 2>/dev/null | tr -d '\r' | head -n1)
  published_ports=""
  [[ -n "$cid" ]] && published_ports=$(docker port "$cid" 2>/dev/null | tr -d '\r' || true)
  if [[ -z "$published_ports" ]]; then
    ok "${svc} no publica puertos al host (preserva Seguridad S2)"
  else
    fail "${svc} aislamiento de puertos S2" "publicado en ${published_ports}"
  fi

  nets=""
  [[ -n "$cid" ]] && nets=$(docker inspect -f '{{range $n, $_ := .NetworkSettings.Networks}}{{$n}} {{end}}' "$cid" 2>/dev/null | tr -d '\r' || true)
  if [[ "$nets" =~ ^[^\ ]*${expected_net}\ $ ]]; then
    ok "${svc} aislado exclusivamente en la red interna ${expected_net} (preserva Seguridad S3)"
  else
    fail "${svc} aislamiento de red S3" "redes detectadas: ${nets:-ninguna}"
  fi

  in_rec=$(psql_exec "$svc" "$db" "SELECT pg_is_in_recovery();" || true)
  if [[ "$in_rec" == "$expected_rec" ]]; then
    ok "${svc}: pg_is_in_recovery() = '${in_rec}' (${role})"
  else
    fail "${svc}: pg_is_in_recovery()" "esperado '${expected_rec}', obtenido '${in_rec:-vacio}'"
  fi

  if [[ "$role" == "primary" ]]; then
    wal_lvl=$(psql_exec "$svc" "$db" "SHOW wal_level;" || true)
    if [[ "$wal_lvl" == "replica" || "$wal_lvl" == "logical" ]]; then
      ok "${svc}: wal_level = '${wal_lvl}'"
    else
      fail "${svc}: wal_level" "obtenido '${wal_lvl:-vacio}'"
    fi
  else
    has_signal=$($COMPOSE exec -T "$svc" sh -c '[ -f "${PGDATA}/standby.signal" ] && echo yes || echo no' 2>/dev/null | tr -d '\r' || true)
    if [[ "$has_signal" == "yes" ]]; then
      ok "${svc}: archivo standby.signal presente en \$PGDATA"
    else
      fail "${svc}: standby.signal en \$PGDATA" "no encontrado"
    fi

    # Una replica Hot Spare debe rechazar escrituras mientras esta en recovery.
    if $COMPOSE exec -T "$svc" sh -c 'PGPASSWORD="$POSTGRES_PASSWORD" psql -v ON_ERROR_STOP=1 -U postgres -d "'"$db"'" -c "CREATE TABLE _ro_check(id int);"' >/dev/null 2>&1; then
      fail "${svc}: proteccion read-only en Hot Spare" "permitio CREATE TABLE en modo standby"
      psql_exec "$svc" "$db" "DROP TABLE IF EXISTS _ro_check;" >/dev/null 2>&1 || true
    else
      ok "${svc}: rechaza escrituras directas en modo Hot Standby (read-only transaction)"
    fi
  fi
done

# =============================================================================
# FASE 2: Estado 'streaming' en pg_stat_replication y Physical Slots
# =============================================================================
section "2. Estado 'streaming' en pg_stat_replication y slots de replicacion"

for pair in \
  "auth-db-primary:auth-db-replica:auth:auth_replica_slot" \
  "messages-db-primary:messages-db-replica:messages:messages_replica_slot"; do
  IFS=':' read -r primary replica db slot <<< "$pair"

  if wait_streaming "$primary" "$db" "$replica" 20; then
    repl_info=$(psql_exec "$primary" "$db" \
      "SELECT application_name || '|' || state || '|' || sync_state || '|' || COALESCE(pg_wal_lsn_diff(sent_lsn, replay_lsn)::text, '0') FROM pg_stat_replication WHERE application_name = '${replica}' LIMIT 1;")
    IFS='|' read -r app_name st sync_st lag_bytes <<< "$repl_info"
    ok "${primary} -> ${replica}: pg_stat_replication state='${st}', sync_state='${sync_st}', replay_lag=${lag_bytes} bytes"
  else
    fail "${primary} -> ${replica}: pg_stat_replication en estado 'streaming'"
  fi

  slot_info=$(psql_exec "$primary" "$db" \
    "SELECT slot_type || '|' || active::text FROM pg_replication_slots WHERE slot_name = '${slot}';" || true)
  if [[ "$slot_info" == "physical|true" || "$slot_info" == "physical|t" ]]; then
    ok "${primary}: slot '${slot}' activo (slot_type=physical, active=true)"
  else
    fail "${primary}: slot '${slot}' activo" "obtenido '${slot_info:-ausente}'"
  fi
done

# =============================================================================
# FASE 3: Replicacion WAL en Tiempo Real (Relacional + PostGIS)
# =============================================================================
section "3. Replicacion inmediata de datos Primario -> Hot Spare"

# 3.1 Par auth-db (PostgreSQL 18)
PROBE_TOKEN_AUTH="probe-auth-$(date +%s)-$$"
PROBE_TABLES_CREATED+=("auth-db-primary:auth")
psql_exec "auth-db-primary" "auth" "
  CREATE TABLE IF NOT EXISTS public._p4_replication_probe (
    probe_id TEXT PRIMARY KEY,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
  );
  TRUNCATE TABLE public._p4_replication_probe;
" >/dev/null

psql_exec "auth-db-primary" "auth" \
  "INSERT INTO public._p4_replication_probe (probe_id, created_at) VALUES ('${PROBE_TOKEN_AUTH}', clock_timestamp());" >/dev/null

replicated_auth=""
for _ in $(seq 1 50); do
  replicated_auth=$(psql_exec "auth-db-replica" "auth" \
    "SELECT probe_id || '|' || GREATEST(1, ROUND(EXTRACT(EPOCH FROM (COALESCE(pg_last_xact_replay_timestamp(), clock_timestamp()) - created_at)) * 1000))::int FROM public._p4_replication_probe WHERE probe_id = '${PROBE_TOKEN_AUTH}';" || true)
  [[ "$replicated_auth" == "${PROBE_TOKEN_AUTH}|"* ]] && break
  sleep 0.05
done

if [[ "$replicated_auth" == "${PROBE_TOKEN_AUTH}|"* ]]; then
  auth_repl_ms="${replicated_auth#*|}"
  ok "auth-db: registro '${PROBE_TOKEN_AUTH}' replicado en auth-db-replica (replay WAL <= ${auth_repl_ms} ms)"
else
  fail "auth-db: replicacion inmediata hacia auth-db-replica"
fi

# 3.2 Par messages-db (PostgreSQL 18 + PostGIS 3.6)
PROBE_TOKEN_MSG="probe-postgis-$(date +%s)-$$"
PROBE_TABLES_CREATED+=("messages-db-primary:messages")
psql_exec "messages-db-primary" "messages" "
  CREATE EXTENSION IF NOT EXISTS postgis;
  CREATE TABLE IF NOT EXISTS public._p4_replication_probe (
    probe_id TEXT PRIMARY KEY,
    content  TEXT NOT NULL,
    location GEOGRAPHY(Point, 4326) NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
  );
  TRUNCATE TABLE public._p4_replication_probe;
" >/dev/null

psql_exec "messages-db-primary" "messages" "
  INSERT INTO public._p4_replication_probe (probe_id, content, location, created_at)
  VALUES (
    '${PROBE_TOKEN_MSG}',
    'Sonda PostGIS UNAL Bogota',
    ST_GeogFromText('SRID=4326;POINT(-74.0834 4.6371)'),
    clock_timestamp()
  );
" >/dev/null

replicated_msg=""
for _ in $(seq 1 50); do
  replicated_msg=$(psql_exec "messages-db-replica" "messages" "
    SELECT probe_id || '|' || GREATEST(1, ROUND(EXTRACT(EPOCH FROM (COALESCE(pg_last_xact_replay_timestamp(), clock_timestamp()) - created_at)) * 1000))::int
    FROM public._p4_replication_probe
    WHERE probe_id = '${PROBE_TOKEN_MSG}'
      AND ST_DWithin(location, ST_GeogFromText('SRID=4326;POINT(-74.0834 4.6371)'), 10);
  " || true)
  [[ "$replicated_msg" == "${PROBE_TOKEN_MSG}|"* ]] && break
  sleep 0.05
done

if [[ "$replicated_msg" == "${PROBE_TOKEN_MSG}|"* ]]; then
  msg_repl_ms="${replicated_msg#*|}"
  ok "messages-db (PostGIS): punto geoespacial replicado y consultable con ST_DWithin en messages-db-replica (replay WAL <= ${msg_repl_ms} ms)"
else
  fail "messages-db (PostGIS): replicacion geoespacial hacia messages-db-replica"
fi

# =============================================================================
# FASE 4: Promocion de Replica Hot Spare (`pg_ctl promote`) sin Perdida de Datos
# =============================================================================
promote_and_verify_pair() {
  local primary="$1" replica="$2" db="$3" label="$4"

  section "4.${label} Failover y promocion de Hot Spare (${primary} -> ${replica})"

  # 1. Insertar lote centinela previo a la falla del primario (5 filas).
  local sentinel_prefix="pre-failover-${db}-$(date +%s)"
  psql_exec "$primary" "$db" "
    CREATE TABLE IF NOT EXISTS public._p4_replication_probe_failover (
      seq INT PRIMARY KEY,
      marker TEXT NOT NULL
    );
    TRUNCATE TABLE public._p4_replication_probe_failover;
    INSERT INTO public._p4_replication_probe_failover (seq, marker)
    SELECT g, '${sentinel_prefix}-' || g FROM generate_series(1, 5) AS g;
  " >/dev/null

  local primary_lsn
  primary_lsn=$(psql_exec "$primary" "$db" "SELECT pg_current_wal_lsn();")

  # Esperar confirmacion de replay de las 5 filas antes de detener el primario.
  local pre_count=0
  for _ in $(seq 1 50); do
    pre_count=$(psql_exec "$replica" "$db" "SELECT count(*) FROM public._p4_replication_probe_failover WHERE marker LIKE '${sentinel_prefix}-%';" || echo 0)
    [[ "$pre_count" == "5" ]] && break
    sleep 0.1
  done
  info "LSN primario antes del fallo: ${primary_lsn} (${pre_count}/5 registros centinela confirmados en ${replica})"

  # 2. Simular caida del nodo primario.
  DIRTY_PROMOTED_PAIRS+=("${primary}:${replica}:${db}")
  STOPPED_PRIMARIES+=("${primary}:${db}")
  $COMPOSE stop "$primary" >/dev/null 2>&1
  ok "Caida simulada del primario (${primary} detenido)"

  # 3. Promover el Hot Spare con pg_ctl promote (midiendo el tiempo real dentro del contenedor).
  local promote_ms
  promote_ms=$($COMPOSE exec -T -u postgres "$replica" sh -c '
    t0=$(awk "{print int(\$1*1000)}" /proc/uptime)
    pg_ctl promote -D "$PGDATA" -W -t 15 >/dev/null 2>&1 || exit 1
    while [ "$(psql -U postgres -d "'"$db"'" -tAc "SELECT pg_is_in_recovery()")" != "f" ]; do
      sleep 0.02
    done
    t1=$(awk "{print int(\$1*1000)}" /proc/uptime)
    echo $((t1 - t0))
  ' 2>/dev/null | tr -d '\r' || true)
  if [[ -n "$promote_ms" && "$promote_ms" =~ ^[0-9]+$ ]]; then
    ok "${replica} promovido a primario mediante 'pg_ctl promote' en ${promote_ms} ms (pg_is_in_recovery() = 'f')"
  else
    fail "${replica}: ejecucion de pg_ctl promote"
    return 1
  fi

  # 4. Verificar 0 perdida de datos pre-failover y capacidad de escritura post-failover.
  local post_count
  post_count=$(psql_exec "$replica" "$db" "SELECT count(*) FROM public._p4_replication_probe_failover WHERE marker LIKE '${sentinel_prefix}-%';" || echo 0)
  if [[ "$post_count" == "5" ]]; then
    ok "${replica}: 0 perdida de datos tras la promocion (5/5 registros pre-failover intactos)"
  else
    fail "${replica}: conservacion de datos tras promocion" "esperados 5, encontrados ${post_count}"
  fi

  if psql_exec "$replica" "$db" \
    "INSERT INTO public._p4_replication_probe_failover (seq, marker) VALUES (6, 'post-promote-write-${sentinel_prefix}');" >/dev/null; then
    local total_after_write
    total_after_write=$(psql_exec "$replica" "$db" "SELECT count(*) FROM public._p4_replication_probe_failover;")
    ok "${replica}: acepta escrituras como nuevo primario promovido (total filas=${total_after_write}/6)"
  else
    fail "${replica}: escritura sobre el Hot Spare promovido"
  fi

  # 5. Restaurar el par inmediatamente y verificar retorno a 'streaming'.
  psql_exec "$primary" "$db" "SELECT 1;" >/dev/null 2>&1 || $COMPOSE start "$primary" >/dev/null 2>&1
  wait_healthy "$primary" 45
  psql_exec "$primary" "$db" "
    DROP TABLE IF EXISTS public._p4_replication_probe_failover;
    DROP TABLE IF EXISTS public._p4_replication_probe;
  " >/dev/null 2>&1 || true

  resync_pair "$primary" "$replica" "$db"
  STOPPED_PRIMARIES=()
  DIRTY_PROMOTED_PAIRS=()

  if wait_healthy "$replica" 45 && wait_streaming "$primary" "$db" "$replica" 20; then
    ok "${primary} -> ${replica}: re-sincronizado y nuevamente en 'healthy' + 'streaming'"
  else
    fail "${primary} -> ${replica}: re-sincronizacion posterior a la prueba de promocion"
  fi
}

if (( SKIP_PROMOTE == 0 )); then
  case "$PROMOTE_TARGET" in
    messages)
      promote_and_verify_pair "messages-db-primary" "messages-db-replica" "messages" "1"
      ;;
    auth)
      promote_and_verify_pair "auth-db-primary" "auth-db-replica" "auth" "1"
      ;;
    both)
      promote_and_verify_pair "messages-db-primary" "messages-db-replica" "messages" "1"
      promote_and_verify_pair "auth-db-primary" "auth-db-replica" "auth" "2"
      ;;
    *)
      fail "Parametro --promote-target invalido: ${PROMOTE_TARGET}"
      ;;
  esac
else
  info "Fase 4 omitida por --skip-promote."
fi

# Limpieza explicita de tablas de sonda restantes.
for entry in "${PROBE_TABLES_CREATED[@]}"; do
  IFS=':' read -r primary db <<< "$entry"
  psql_exec "$primary" "$db" "DROP TABLE IF EXISTS public._p4_replication_probe;" >/dev/null 2>&1 || true
done
PROBE_TABLES_CREATED=()

printf '\n%s=============================================================================%s\n' "$BOLD$CYAN" "$RESET"
printf '%sResultado Final:%s %s%d PASS%s, %s%d FAIL%s\n' "$BOLD" "$RESET" "$GREEN" "$PASS" "$RESET" "$RED" "$FAIL" "$RESET"
printf '%s=============================================================================%s\n' "$BOLD$CYAN" "$RESET"

(( FAIL == 0 ))
