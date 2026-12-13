#!/bin/sh
# =============================================================================
# P4 - Reliability, Escenario 1: Replication Pattern (Hot Spare)
# =============================================================================
# Wrapper del entrypoint oficial de PostgreSQL para los nodos primarios
# (auth-db-primary y messages-db-primary).
#
# Si el volumen de datos es nuevo, docker-entrypoint.sh ejecutara
# /docker-entrypoint-initdb.d/00-init-replication.sh automaticamente.
# Si el volumen ya existia desde el Prototipo 3 (PG_VERSION presente),
# docker-entrypoint.sh omite initdb.d; este wrapper reconcilia de forma
# idempotente pg_hba.conf, el rol de replicacion y el physical replication slot
# sin perder los datos previos, y luego delega con exec a docker-entrypoint.sh.
# =============================================================================
set -eu

REPLICATION_USER="${REPLICATION_USER:-replicator}"
REPLICATION_PASSWORD="${REPLICATION_PASSWORD:-geopicto-repl-secret}"
REPLICATION_SLOT="${REPLICATION_SLOT:-replica_slot}"
PGDATA_DIR="${PGDATA:-/var/lib/postgresql/18/docker}"

reconcile_existing_primary() {
  HBA_FILE="${PGDATA_DIR}/pg_hba.conf"
  HBA_MARKER="# P4 Hot Spare Streaming Replication"
  if [ -f "${HBA_FILE}" ] && ! grep -q "${HBA_MARKER}" "${HBA_FILE}"; then
    echo "[db-replication:primary] Actualizando pg_hba.conf en volumen existente (${PGDATA_DIR})..."
    cat >> "${HBA_FILE}" <<EOF

${HBA_MARKER}
host    replication     ${REPLICATION_USER}     0.0.0.0/0               scram-sha-256
host    replication     ${REPLICATION_USER}     ::/0                    scram-sha-256
EOF
  fi

  # Reconciliar rol y slot en segundo plano apenas postgres acepte consultas SQL.
  (
    attempt=0
    while [ "${attempt}" -lt 60 ]; do
      attempt=$((attempt + 1))
      if pg_isready -U "${POSTGRES_USER:-postgres}" -d "${POSTGRES_DB:-postgres}" >/dev/null 2>&1; then
        if PGPASSWORD="${POSTGRES_PASSWORD:-postgres}" psql -v ON_ERROR_STOP=1 \
          --username "${POSTGRES_USER:-postgres}" \
          --dbname "${POSTGRES_DB:-postgres}" \
          -v repl_user="${REPLICATION_USER}" \
          -v repl_pass="${REPLICATION_PASSWORD}" \
          -v repl_slot="${REPLICATION_SLOT}" <<'EOSQL' >/dev/null 2>&1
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
        then
          echo "[db-replication:primary] Rol '${REPLICATION_USER}' y slot '${REPLICATION_SLOT}' reconciliados."
          exit 0
        fi
      fi
      sleep 1
    done
    echo "[db-replication:primary] ADVERTENCIA: No se pudo reconciliar rol/slot tras 60s." >&2
  ) &
}

if [ -s "${PGDATA_DIR}/PG_VERSION" ]; then
  reconcile_existing_primary
fi

exec /usr/local/bin/docker-entrypoint.sh "$@"
