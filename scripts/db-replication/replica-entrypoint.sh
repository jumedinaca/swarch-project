#!/bin/sh
# =============================================================================
# P4 - Reliability, Escenario 1: Replication Pattern (Hot Spare)
# =============================================================================
# Entrypoint para las replicas Hot Spare de PostgreSQL 18 / PostGIS 3.6
# (auth-db-replica y messages-db-replica).
#
# Flujo de arranque:
#   1. Prepara PGDATA con permisos estrictos 0700 pertenecientes a postgres,
#      y configura ~/.pgpass para autenticacion SCRAM-SHA-256 sin exponer
#      secretos en la linea de comandos de procesos persistentes.
#   2. Si PGDATA aun no contiene un cluster inicializado (PG_VERSION ausente),
#      espera a que el nodo primario acepte conexiones y clona fisicamente el
#      cluster con pg_basebackup (-Fp -Xs -R -S <slot>), lo que genera
#      automaticamente standby.signal y primary_conninfo / primary_slot_name
#      en postgresql.auto.conf.
#   3. Inicia postgres en modo Hot Standby (lectura en caliente + recepcion
#      continua de WAL via walreceiver), listo para promocion inmediata con
#      `pg_ctl promote` ante falla del primario.
# =============================================================================
set -eu

PRIMARY_HOST="${PRIMARY_HOST:?falta PRIMARY_HOST}"
PRIMARY_PORT="${PRIMARY_PORT:-5432}"
REPLICATION_USER="${REPLICATION_USER:-replicator}"
REPLICATION_PASSWORD="${REPLICATION_PASSWORD:-geopicto-repl-secret}"
REPLICATION_SLOT="${REPLICATION_SLOT:-replica_slot}"
REPLICA_NAME="${REPLICA_NAME:-$(hostname)}"
PGDATA_DIR="${PGDATA:-/var/lib/postgresql/18/docker}"

log() {
  echo "[db-replication:replica:${REPLICA_NAME}] $*"
}

as_postgres() {
  if [ "$(id -u)" = "0" ]; then
    if command -v gosu >/dev/null 2>&1; then
      gosu postgres "$@"
    elif command -v su-exec >/dev/null 2>&1; then
      su-exec postgres "$@"
    else
      su -m postgres -c "$*"
    fi
  else
    "$@"
  fi
}

# Asegurar estructura de directorios y permisos requeridos por PostgreSQL 18.
mkdir -p "${PGDATA_DIR}"
if [ "$(id -u)" = "0" ]; then
  chown -R postgres:postgres /var/lib/postgresql "${PGDATA_DIR}"
fi
chmod 0700 "${PGDATA_DIR}"

# Configurar .pgpass del usuario postgres para el proceso walreceiver.
PG_HOME="$(getent passwd postgres | cut -d: -f6)"
PG_HOME="${PG_HOME:-/var/lib/postgresql}"
PGPASS_FILE="${PG_HOME}/.pgpass"
printf '%s:%s:replication:%s:%s\n*:*:*:%s:%s\n' \
  "${PRIMARY_HOST}" "${PRIMARY_PORT}" "${REPLICATION_USER}" "${REPLICATION_PASSWORD}" \
  "${REPLICATION_USER}" "${REPLICATION_PASSWORD}" > "${PGPASS_FILE}"
if [ "$(id -u)" = "0" ]; then
  chown postgres:postgres "${PGPASS_FILE}"
fi
chmod 0600 "${PGPASS_FILE}"

# Bootstrap inicial mediante pg_basebackup si el volumen de la replica esta vacio.
if [ ! -s "${PGDATA_DIR}/PG_VERSION" ]; then
  log "Esperando disponibilidad del primario en ${PRIMARY_HOST}:${PRIMARY_PORT}..."
  attempt=0
  until pg_isready -h "${PRIMARY_HOST}" -p "${PRIMARY_PORT}" >/dev/null 2>&1; do
    attempt=$((attempt + 1))
    if [ "${attempt}" -ge 60 ]; then
      log "ERROR: El primario ${PRIMARY_HOST}:${PRIMARY_PORT} no respondio tras 60 intentos."
      exit 1
    fi
    sleep 1
  done

  CONNINFO="host=${PRIMARY_HOST} port=${PRIMARY_PORT} user=${REPLICATION_USER} password=${REPLICATION_PASSWORD} application_name=${REPLICA_NAME}"

  basebackup_ok=0
  attempt=0
  while [ "${attempt}" -lt 15 ]; do
    attempt=$((attempt + 1))
    rm -rf "${PGDATA_DIR:?}"/* "${PGDATA_DIR}"/.[!.]* "${PGDATA_DIR}"/..?* 2>/dev/null || true

    log "Ejecutando pg_basebackup desde ${PRIMARY_HOST}:${PRIMARY_PORT} (slot=${REPLICATION_SLOT}, intento=${attempt})..."
    if PGPASSFILE="${PGPASS_FILE}" PGPASSWORD="${REPLICATION_PASSWORD}" \
      as_postgres pg_basebackup \
        -d "${CONNINFO}" \
        -D "${PGDATA_DIR}" \
        -Fp \
        -Xs \
        -P \
        -R \
        -S "${REPLICATION_SLOT}"; then
      basebackup_ok=1
      break
    fi

    log "pg_basebackup aun no completado (posible reconciliacion inicial del primario); reintentando en 2s..."
    sleep 2
  done

  if [ "${basebackup_ok}" -ne 1 ]; then
    log "ERROR: Fallo pg_basebackup tras ${attempt} intentos."
    exit 1
  fi

  # Garantizar que standby.signal exista explicitamente en PGDATA.
  if [ ! -f "${PGDATA_DIR}/standby.signal" ]; then
    as_postgres touch "${PGDATA_DIR}/standby.signal"
  fi
  chmod 0700 "${PGDATA_DIR}"
  log "Base backup completado exitosamente; standby.signal activo en ${PGDATA_DIR}."
else
  log "Volumen de replica existente detectado en ${PGDATA_DIR}."
fi

exec_as_postgres() {
  if [ "$(id -u)" = "0" ]; then
    if command -v gosu >/dev/null 2>&1; then
      exec gosu postgres "$@"
    elif command -v su-exec >/dev/null 2>&1; then
      exec su-exec postgres "$@"
    else
      exec su -m postgres -c "$*"
    fi
  else
    exec "$@"
  fi
}

log "Iniciando PostgreSQL Hot Spare (hot_standby=on)..."
exec_as_postgres postgres \
  -D "${PGDATA_DIR}" \
  -c hot_standby=on \
  -c wal_level=replica \
  -c max_wal_senders=10 \
  -c max_replication_slots=10 \
  -c hot_standby_feedback=on \
  -c wal_log_hints=on
