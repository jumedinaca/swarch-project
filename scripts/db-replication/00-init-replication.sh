#!/bin/sh
# =============================================================================
# P4 - Reliability, Escenario 1: Replication Pattern (Hot Spare)
# =============================================================================
# Script de inicializacion del nodo primario PostgreSQL (montado en
# /docker-entrypoint-initdb.d/00-init-replication.sh).
#
# Se ejecuta automaticamente cuando el volumen del primario (auth_data o
# messages_data) se inicializa por primera vez:
#   1. Autoriza conexiones de streaming replication (scram-sha-256) en pg_hba.conf
#      dentro de la red aislada *_db_net (internal: true).
#   2. Crea el rol dedicado de minimo privilegio para replicacion (REPLICATION
#      LOGIN, sin SUPERUSER).
#   3. Crea el physical replication slot para evitar que el primario recicle
#      segmentos WAL requeridos por el Hot Spare.
# =============================================================================
set -eu

REPLICATION_USER="${REPLICATION_USER:-replicator}"
REPLICATION_PASSWORD="${REPLICATION_PASSWORD:-geopicto-repl-secret}"
REPLICATION_SLOT="${REPLICATION_SLOT:-replica_slot}"
PGDATA_DIR="${PGDATA:-/var/lib/postgresql/18/docker}"

echo "[db-replication:init] Configurando rol '${REPLICATION_USER}' y slot '${REPLICATION_SLOT}' en ${PGDATA_DIR}..."

HBA_FILE="${PGDATA_DIR}/pg_hba.conf"
HBA_MARKER="# P4 Hot Spare Streaming Replication"
if [ -f "${HBA_FILE}" ] && ! grep -q "${HBA_MARKER}" "${HBA_FILE}"; then
  cat >> "${HBA_FILE}" <<EOF

${HBA_MARKER}
host    replication     ${REPLICATION_USER}     0.0.0.0/0               scram-sha-256
host    replication     ${REPLICATION_USER}     ::/0                    scram-sha-256
EOF
fi

psql -v ON_ERROR_STOP=1 \
  --username "${POSTGRES_USER:-postgres}" \
  --dbname "${POSTGRES_DB:-postgres}" \
  -v repl_user="${REPLICATION_USER}" \
  -v repl_pass="${REPLICATION_PASSWORD}" \
  -v repl_slot="${REPLICATION_SLOT}" <<'EOSQL'
SELECT format('CREATE ROLE %I WITH REPLICATION LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD %L', :'repl_user', :'repl_pass')
WHERE NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = :'repl_user')
\gexec

SELECT format('ALTER ROLE %I WITH REPLICATION LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD %L', :'repl_user', :'repl_pass')
\gexec

SELECT pg_create_physical_replication_slot(:'repl_slot')
WHERE NOT EXISTS (
  SELECT 1 FROM pg_catalog.pg_replication_slots WHERE slot_name = :'repl_slot'
);

SELECT pg_reload_conf();
EOSQL

echo "[db-replication:init] Primario listo para streaming replication."
