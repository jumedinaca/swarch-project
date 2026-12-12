#!/bin/sh
# =============================================================================
# P4 - Reliability, Escenario 2: Service Discovery Pattern (auto-registro)
# =============================================================================
# Entrypoint comun de los 7 servicios que enruta el gateway (Go, Python y
# Elixir). Arranca el proceso original del servicio y mantiene su instancia
# registrada en Consul, sin tocar el codigo de dominio.
#
#   entrypoint: ["/bin/sh", "/opt/consul-register.sh"]
#   command:    <el CMD original del Dockerfile>
#
# Ciclo de vida:
#   1. Arranca el servicio y registra la instancia con un healthcheck HTTP a
#      /health. Consul la deja en "critical" hasta que /health responde 2xx, asi
#      que no recibe trafico antes de estar lista.
#   2. Cada REGISTER_INTERVAL segundos comprueba que sigue registrada. Si Consul
#      se reinicio (pierde el catalogo) o la retiro por pasar demasiado tiempo en
#      "critical", la vuelve a registrar. Si Consul no responde, el servicio
#      sigue funcionando y se reintenta.
#   3. Con SIGTERM/SIGINT: se desregistra, espera DRAIN_SECONDS a que los
#      gateways renueven su lista de instancias, reenvia la senal al servicio y
#      espera a que termine.
#
# Variables:
#   SERVICE_NAME      (obligatoria) nombre logico; es el <nombre> de lb://<nombre>
#   SERVICE_PORT      puerto HTTP (8080)
#   SERVICE_ADDRESS   direccion alcanzable desde gateway_net. Por defecto el
#                     HOSTNAME (id corto del contenedor): Docker lo resuelve en
#                     cada red y es unico, asi cada replica tiene direccion e ID
#                     propios sin configuracion adicional. No se usa la IP porque
#                     Docker puede reasignarla a otro contenedor.
#   CONSUL_HTTP_ADDR  API de Consul (http://consul:8500)
#
# Requiere: sh, setsid y curl (el wget de BusyBox no soporta PUT).
# =============================================================================
set -u

: "${SERVICE_NAME:?falta SERVICE_NAME}"
CONSUL_HTTP_ADDR="${CONSUL_HTTP_ADDR:-http://consul:8500}"
SERVICE_PORT="${SERVICE_PORT:-8080}"
SERVICE_ADDRESS="${SERVICE_ADDRESS:-$(hostname)}"
SERVICE_ID="${SERVICE_NAME}-${SERVICE_ADDRESS}"
CHECK_INTERVAL="${CHECK_INTERVAL:-5s}"
CHECK_TIMEOUT="${CHECK_TIMEOUT:-3s}"
DEREGISTER_AFTER="${DEREGISTER_AFTER:-1m}"
REGISTER_INTERVAL="${REGISTER_INTERVAL:-5}"
# Mayor que loadbalancer.cache.ttl del gateway (5 s).
DRAIN_SECONDS="${DRAIN_SECONDS:-7}"
# Tope para el apagado de la app. DRAIN_SECONDS + STOP_TIMEOUT debe caber en
# stop_grace_period (docker-compose.yml).
STOP_TIMEOUT="${STOP_TIMEOUT:-15}"

log() { echo "[consul-register] $*"; }

# Imprime el codigo HTTP ("000" si Consul no responde).
consul_api() { # consul_api METODO ruta [json]
  curl -s -o /dev/null -w '%{http_code}' --max-time 3 -X "$1" \
    ${3:+-H 'Content-Type: application/json' --data "$3"} "${CONSUL_HTTP_ADDR}$2"
}

register() {
  code=$(consul_api PUT /v1/agent/service/register "{
    \"ID\": \"$SERVICE_ID\",
    \"Name\": \"$SERVICE_NAME\",
    \"Address\": \"$SERVICE_ADDRESS\",
    \"Port\": $SERVICE_PORT,
    \"Check\": {
      \"Name\": \"GET /health\",
      \"HTTP\": \"http://$SERVICE_ADDRESS:$SERVICE_PORT/health\",
      \"Interval\": \"$CHECK_INTERVAL\",
      \"Timeout\": \"$CHECK_TIMEOUT\",
      \"DeregisterCriticalServiceAfter\": \"$DEREGISTER_AFTER\"
    }
  }")
  if [ "$code" = 200 ]; then
    log "$SERVICE_ID registrado en Consul"
  else
    log "no se pudo registrar $SERVICE_ID (HTTP $code); se reintenta"
  fi
}

deregister() {
  code=$(consul_api PUT "/v1/agent/service/deregister/$SERVICE_ID")
  log "$SERVICE_ID desregistrado de Consul (HTTP $code)"
}

# El servicio corre en su propio grupo de procesos: varios CMD son "sh -c" o
# "uv run", y la senal debe llegar tambien al proceso real.
setsid "$@" &
child=$!

stopping=0
trap 'stopping=1' TERM INT

while [ "$stopping" = 0 ] && kill -0 "$child" 2>/dev/null; do
  # 404 = Consul responde pero no conoce la instancia. Con 200 no se vuelve a
  # registrar para no alterar el estado del check.
  code=$(consul_api GET "/v1/agent/service/$SERVICE_ID")
  [ "$code" = 404 ] && [ "$stopping" = 0 ] && register
  # "sleep &" + "wait": la senal interrumpe la espera de inmediato.
  sleep "$REGISTER_INTERVAL" &
  wait $!
done

deregister

if [ "$stopping" = 1 ]; then
  log "drenando ${DRAIN_SECONDS}s antes de detener el servicio"
  sleep "$DRAIN_SECONDS"
  # "-PID" = todo el grupo. Sin "--": el kill de dash (Debian) no lo acepta.
  kill -TERM "-$child" 2>/dev/null
  waited=0
  while kill -0 "-$child" 2>/dev/null && [ "$waited" -lt "$STOP_TIMEOUT" ]; do
    sleep 1
    waited=$((waited + 1))
  done
  log "servicio detenido"
fi

# Conserva el codigo de salida del servicio: si fallo, Docker lo reinicia.
wait "$child"
exit $?
