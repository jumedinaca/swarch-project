#!/usr/bin/env python3
"""
Generador de la Vista de Componentes y Conectores (C&C) P4 de GeoPicto.

Reproduce el estilo de docs/diagrams/p3/C&C View P3.svg (mismas formas,
colores y conectores) y agrega la topologia de P4:

  - P&S 1  Load Balancer  : reverse-proxy (LB L7 least_conn) -> pool api-gateway x2
  - P&S 2  Cache-Aside    : messages -> redis (RESP, DB 2) + gzip en reverse-proxy
  - Rel 1  Replication    : auth-db / messages-db primario -> replica Hot Spare (WAL)
  - Rel 2  Service Disc.  : consul (registro + healthcheck de 7 servicios,
                            resolucion lb:// desde api-gateway)
  - Rel 3  Cluster        : auth x2, messages x2, network x2 y broker
                            rabbitmq-1/2/3 (Quorum Queues) detras de rabbitmq-lb
  - Rel 4  Circuit Breaker: Resilience4j + Fallback dentro de api-gateway; marca
                            "CB" en cada conector protegido
  - Interop               : cliente GIS externo (GeoJSON RFC 7946 / CloudEvents
                            v1.0) y Adapter / Anti-Corruption Layer en messages

Uso (desde la raiz del repo):
    python3 docs/diagrams/editables/cc_view_p4.py

Salida: docs/diagrams/p4/C&C View P4.svg (no editar el SVG a mano: se
regenera desde este script). Solo requiere Python 3, sin dependencias.
"""
from pathlib import Path

W, H = 1520, 1150

# ---------------------------------------------------------------------------
# Paleta (identica a P3) + colores de P4
# ---------------------------------------------------------------------------
PRESENTATION = ("#f8cecc", "#b85450")
GATEWAY = ("#e1d5e7", "#9673a6")
LOGIC = ("#dae8fc", "#6c8ebf")
PROXY = ("#ffe6cc", "#d79b00")
EXTERNAL = ("#f5f5f5", "#666666")
REGISTRY = ("#cffafe", "#0e7490")
DATA = ("#d5e8d4", "#82b366", "#e6f4e5")
CACHE = ("#ffe6cc", "#d79b00", "#fff2e0")
BADGE = ("#0f766e", "#ffffff")

C_HTTPS = "#7e22ce"
C_HTTP = "#0f766e"
C_REST = "#dc2626"
C_GQL = "#2563eb"
C_WS = "#16a34a"
C_SEC = "#c2410c"
C_REG = "#0891b2"
C_WAL = "#1d4ed8"
C_CACHE = "#a16207"
C_DARK = "#111111"

out: list[str] = []


def emit(s: str) -> None:
    out.append(s)


def esc(t: str) -> str:
    return t.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def text(x, y, t, size=9.8, weight=None, fill="#111111", anchor="middle", rotate=None):
    a = f' font-weight="{weight}"' if weight else ""
    r = f' transform="rotate({rotate} {x:g},{y:g})"' if rotate is not None else ""
    emit(f'<text x="{x:g}" y="{y:g}" font-size="{size}"{a} fill="{fill}" text-anchor="{anchor}"{r}>{esc(t)}</text>')


def badge(x, y):
    """Marca de elemento nuevo o modificado en P4."""
    emit(f'<rect x="{x}" y="{y}" width="20" height="11" rx="3" fill="{BADGE[0]}"/>')
    text(x + 10, y + 8.5, "P4", 7.5, 700, BADGE[1])


def component(x, y, w, h, colors, lines, new=False, stacked=False, size=9.8):
    """Componente UML (rectangulo con dos pestanas), como en P3.

    stacked=True dibuja una copia desplazada detras: varias instancias del
    mismo componente (cluster activo-activo o pool balanceado).
    """
    f, s = colors
    if stacked:
        emit(f'<rect x="{x+7}" y="{y-7}" width="{w}" height="{h}" fill="{f}" stroke="{s}" stroke-width="1.2"/>')
    emit(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" fill="{f}" stroke="{s}" stroke-width="1.2"/>')
    emit(f'<rect x="{x-7}" y="{y+8}" width="14" height="8" fill="{f}" stroke="{s}" stroke-width="1.1"/>')
    emit(f'<rect x="{x-7}" y="{y+22}" width="14" height="8" fill="{f}" stroke="{s}" stroke-width="1.1"/>')
    line_h = 13.3
    top = y + h / 2 - (len(lines) - 1) * line_h / 2 + 3.5
    for i, line in enumerate(lines):
        text(x + w / 2, top + i * line_h, line, size, 700 if i == 0 else None)
    if new:
        badge(x + w - 24, y + 4)


def cylinder(x, y, w, colors, lines, new=False, h=52, size=9.2):
    f, s, top = colors
    rx = w / 2
    emit(f'<path d="M {x},{y} L {x},{y+h} A {rx},7 0 0,0 {x+w},{y+h} L {x+w},{y} Z" fill="{f}" stroke="{s}" stroke-width="1.2"/>')
    emit(f'<ellipse cx="{x+rx}" cy="{y}" rx="{rx}" ry="7" fill="{top}" stroke="{s}" stroke-width="1.2"/>')
    line_h = 12.2
    first = y + h / 2 - (len(lines) - 1) * line_h / 2 + 6
    for i, line in enumerate(lines):
        text(x + rx, first + i * line_h, line, size, 700 if i == 0 else None)
    if new:
        badge(x + w - 22, y + 8)


def path(d, color, width=1.5, dash=None, arrow=True):
    da = f' stroke-dasharray="{dash}"' if dash else ""
    marker = f' marker-end="url(#arr-{color[1:]})"' if arrow else ""
    emit(f'<path d="{d}" fill="none" stroke="{color}" stroke-width="{width}"{da}{marker}/>')


def label(x, y, t, color, size=8.2, anchor="middle", bg=None, rotate=None):
    if bg:
        bx, by, bw, bh = bg
        emit(f'<rect x="{bx}" y="{by}" width="{bw}" height="{bh}" fill="#ffffff"/>')
    text(x, y, t, size, 700, color, anchor, rotate)


def cb_tag(cx, y):
    """Marca del Circuit Breaker sobre un conector protegido."""
    emit(f'<rect x="{cx-11}" y="{y}" width="22" height="12" rx="3" fill="#fff2cc" stroke="#b45309" stroke-width="1"/>')
    text(cx, y + 9, "CB", 7.5, 700, "#92400e")


# ---------------------------------------------------------------------------
# Lienzo
# ---------------------------------------------------------------------------
emit(f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {W} {H}" width="{W}px" height="{H}px" '
     'font-family="Helvetica, Arial, sans-serif">')
emit('<rect width="100%" height="100%" fill="#ffffff"/>')
emit('<defs>')
for color in (C_HTTPS, C_HTTP, C_REST, C_GQL, C_WS, C_SEC, C_REG, C_WAL, C_CACHE, C_DARK):
    emit(f'  <marker id="arr-{color[1:]}" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" '
         f'markerHeight="6" orient="auto"><path d="M 0 1 L 10 5 L 0 9 z" fill="{color}"/></marker>')
emit('</defs>')

emit('<rect x="24" y="20" width="266" height="30" fill="#ffffff" stroke="#000000" stroke-width="1.2"/>')
text(157, 39, "Vista C&C - GeoPicto (Prototipo 4)", 13, None, "#000000")

# --- Fila 1: clientes y borde ------------------------------------------------
component(320, 22, 236, 70, PRESENTATION,
          ["geopicto-mobile (APK Nativo)", "React Native / Android (TLS + CA)", "(HTTPS :443 / WSS :443)"], size=9.5)
component(640, 22, 236, 70, PROXY,
          ["reverse-proxy", "Nginx (TLS 1.2/1.3, HSTS, borde único)", "LB L7 least_conn + gzip"], new=True, size=9.4)
component(960, 26, 206, 62, EXTERNAL, ["Navegador Web", "(HTTPS :443 / WSS :443)"])
component(1220, 26, 236, 62, EXTERNAL, ["Cliente GIS externo", "QGIS / MapLibre / Leaflet (:443)"], new=True, size=9.4)

for y, color, name in ((48, C_HTTPS, "HTTPS"), (68, C_WS, "WSS")):
    path(f"M 556,{y} L 636,{y}", color, 2)
    label(596, y - 6 if name == "HTTPS" else y + 14, name, "#6b21a8" if name == "HTTPS" else "#15803d", 8.5)
    path(f"M 953,{y} L 880,{y}", color, 2)
    label(916, y - 6 if name == "HTTPS" else y + 14, name, "#6b21a8" if name == "HTTPS" else "#15803d", 8.5)
# Interoperabilidad: el cliente GIS entra por el mismo perimetro HTTPS.
path("M 1338,26 L 1338,12 L 840,12 L 840,19", C_HTTPS, 2)
label(1090, 9, "HTTPS: GeoJSON RFC 7946 (?format=geojson) / CloudEvents v1.0 (POST /api/interop/events)", "#6b21a8", 7.8)

# --- Fila 2: presentacion, gateway, registro ---------------------------------
component(360, 134, 195, 64, PRESENTATION, ["geopicto-mobile-web", "TypeScript - React Native Web", "(SPA Estática Nginx :80)"])
component(945, 134, 195, 64, PRESENTATION, ["geopicto-web (SSR)", "TypeScript - Next.js 16", "(Cookies Seguras :3000)"])
path("M 670,92 L 670,112 L 458,112 L 458,132", C_REST, 1.4)
label(564, 108, "HTTP /* (SPA)", "#b91c1c")
path("M 846,92 L 846,112 L 1042,112 L 1042,132", C_REST, 1.4)
label(944, 108, "HTTP /account, /login, /_next/*", "#b91c1c", 8.0)

# Pool de api-gateway con el Circuit Breaker dentro.
gx, gy, gw, gh = 626, 152, 264, 112
component(gx, gy, gw, gh, GATEWAY, [], new=True, stacked=True)
text(gx + gw / 2, gy + 18, "api-gateway ×2 (gateway-1, gateway-2)", 9.8, 700)
text(gx + gw / 2, gy + 31, "Java 21 - Spring Cloud Gateway", 9.4)
text(gx + gw / 2, gy + 44, "JWT + Lista Negra + Rate Limit", 9.4)
text(gx + gw / 2, gy + 57, "Service Discovery lb:// + LoadBalancer", 9.4)
emit(f'<rect x="{gx+14}" y="{gy+66}" width="{gw-28}" height="36" rx="7" fill="#fff2cc" stroke="#b45309" stroke-width="1.3"/>')
text(gx + gw / 2, gy + 81, "Circuit Breaker + Fallback (Resilience4j)", 9.4, 700, "#92400e")
text(gx + gw / 2, gy + 94, "CLOSED → OPEN → HALF_OPEN · 503 + Retry-After", 8.4, None, "#92400e")
badge(gx + gw - 38, gy + 61)

path("M 742,92 L 742,141", C_HTTP, 1.6)
label(736, 122, "HTTP /api/* (LB L7)", C_HTTP, 8.2, "end")
path("M 776,92 L 776,141", C_WS, 1.6)
label(782, 122, "WS /api/ws", "#15803d", 8.2, "start")
path("M 945,176 L 900,176", C_HTTP, 1.5)
label(921, 190, "SSR HTTP", C_HTTP, 8)

component(945, 222, 195, 52, REGISTRY, ["consul (Service Registry)", "HashiCorp Consul 1.20"], new=True)
path("M 897,246 L 941,246", C_REG, 1.6)
label(919, 240, "lb://", C_REG, 8)

# --- Bus REST/GraphQL hacia los servicios -----------------------------------
SLOTS = [140, 380, 620, 860, 1100, 1340]  # centros de columna
SVC_Y, SVC_H, SVC_W = 334, 62, 200
emit(f'<line x1="758" y1="264" x2="758" y2="292" stroke="{C_REST}" stroke-width="1.5"/>')
emit(f'<line x1="{SLOTS[0]}" y1="292" x2="{SLOTS[-1]}" y2="292" stroke="{C_REST}" stroke-width="1.5"/>')

services = [
    (["auth ×2 (auth-1, auth-2)", "Python - FastAPI", "Clúster activo-activo"], True, True, C_REST),
    (["messages ×2 (messages-1, -2)", "Go - net/http · Cache-Aside", "Adapter GeoJSON / CloudEvents"], True, True, C_REST),
    (["network ×2 (network-1, -2)", "Python - Strawberry GQL", "Clúster activo-activo"], True, True, C_GQL),
    (["profile", "Python - FastAPI"], False, False, C_REST),
    (["rating", "Go - net/http"], False, False, C_REST),
    (["reputation", "Go - net/http"], False, False, C_REST),
]
for i, (lines, new, stacked, color) in enumerate(services):
    cx = SLOTS[i]
    component(cx - SVC_W / 2, SVC_Y, SVC_W, SVC_H, LOGIC, lines, new=new, stacked=stacked, size=9.4)
    path(f"M {cx},292 L {cx},{SVC_Y - (9 if stacked else 3)}", color, 1.5)
    if i > 0:  # auth (login/registro) no lleva disyuntor; el resto si
        cb_tag(cx, 296)

# Registro y healthcheck en Consul (7 servicios; realtime tambien se registra).
emit(f'<line x1="{SLOTS[0] - 60}" y1="318" x2="1490" y2="318" stroke="{C_REG}" stroke-width="1.3" stroke-dasharray="5,3"/>')
for cx in SLOTS:
    emit(f'<line x1="{cx - 60}" y1="318" x2="{cx - 60}" y2="{SVC_Y - 1}" stroke="{C_REG}" stroke-width="1.2" stroke-dasharray="3,2"/>')
path("M 1490,318 L 1490,248 L 1143,248", C_REG, 1.4, "5,3")
label(1318, 242, "Registro + healthcheck /health (7 servicios)", C_REG, 8)

# --- Datos ------------------------------------------------------------------
DB_Y = 452
def db_link(x, from_y=SVC_Y + SVC_H):
    emit(f'<line x1="{x}" y1="{from_y}" x2="{x}" y2="{DB_Y - 7}" stroke="{C_DARK}" stroke-width="1.3"/>')

def replica_pair(cx, name, engine):
    left, right = cx - 100, cx + 8
    cylinder(left, DB_Y, 92, DATA, [name, f"primario ({engine})"], size=8.6)
    cylinder(right, DB_Y, 92, DATA, [name, "réplica Hot Spare"], new=True, size=8.6)
    path(f"M {left + 92},{DB_Y + 30} L {right - 3},{DB_Y + 30}", C_WAL, 1.8)
    db_link(left + 46)

replica_pair(SLOTS[0], "auth-db", "PG 18")
replica_pair(SLOTS[1], "messages-db", "PostGIS")
label(SLOTS[0] + 4, DB_Y + 78, "Replicación WAL (streaming)", C_WAL, 8)
label(SLOTS[1] + 4, DB_Y + 78, "Replicación WAL (streaming)", C_WAL, 8)
cylinder(SLOTS[2] - 70, DB_Y, 140, DATA, ["network-db", "MongoDB 8"])
db_link(SLOTS[2])
cylinder(SLOTS[3] - 100, DB_Y, 92, DATA, ["profile-db", "PostgreSQL 18"], size=8.8)
cylinder(SLOTS[3] + 8, DB_Y, 92, DATA, ["minio", "MinIO S3"], size=8.8)
db_link(SLOTS[3] - 54)
db_link(SLOTS[3] + 54)
cylinder(SLOTS[4] - 70, DB_Y, 140, DATA, ["rating-db", "PostgreSQL 18"])
db_link(SLOTS[4])
cylinder(SLOTS[5] - 70, DB_Y, 140, DATA, ["reputation-db", "PostgreSQL 18"])
db_link(SLOTS[5])

# --- Broker: cluster RabbitMQ detras de rabbitmq-lb --------------------------
BUS_Y = 560
emit(f'<line x1="40" y1="{BUS_Y}" x2="1450" y2="{BUS_Y}" stroke="{C_DARK}" stroke-width="1.3" stroke-dasharray="4,3"/>')
for cx in SLOTS:
    x = cx + 110
    emit(f'<path d="M {cx + 100},{SVC_Y + 30} L {x},{SVC_Y + 30} L {x},{BUS_Y}" fill="none" stroke="{C_DARK}" '
         'stroke-width="1.2" stroke-dasharray="4,3"/>')
component(610, 590, 240, 62, GATEWAY,
          ["broker: rabbitmq-lb", "HAProxy TCP :5672 (alias rabbitmq)", "Exchange: geopicto.events"], new=True, size=9.2)
emit(f'<line x1="730" y1="{BUS_Y}" x2="730" y2="590" stroke="{C_DARK}" stroke-width="1.3" stroke-dasharray="4,3"/>')
emit('<rect x="560" y="676" width="340" height="80" rx="6" fill="none" stroke="#2563eb" stroke-width="1.2" stroke-dasharray="6,3"/>')
text(730, 750, "Clúster RabbitMQ 4 · Quorum Queues (Raft, tolera 1 nodo caído)", 8.2, 700, "#1d4ed8")
for i, node in enumerate(("rabbitmq-1", "rabbitmq-2", "rabbitmq-3")):
    nx = 578 + i * 108
    component(nx, 688, 92, 42, GATEWAY, [node, "RabbitMQ 4"], new=True, size=8.8)
    emit(f'<line x1="730" y1="652" x2="{nx + 46}" y2="686" stroke="{C_DARK}" stroke-width="1.2" stroke-dasharray="4,3"/>')

# --- Fila inferior: realtime, moderation, email, mailpit, redis --------------
BOT_Y = 800
component(40, BOT_Y, 190, 64, LOGIC, ["realtime", "Elixir 1.18 - Bandit", "(Difusión WebSocket)"])
component(310, BOT_Y, 200, 64, LOGIC, ["moderation", "Python - FastAPI", "(Reglas YAML)"])
component(930, BOT_Y, 200, 64, LOGIC, ["email", "Python - FastAPI", "(Jinja2 + SMTP + DLQ)"])
component(1180, BOT_Y + 6, 130, 52, EXTERNAL, ["mailpit", "SMTP Dev (:1025)"], size=9.5)
emit(f'<line x1="1130" y1="{BOT_Y + 32}" x2="1177" y2="{BOT_Y + 32}" stroke="#555555" stroke-width="1.3" marker-end="url(#arr-111111)"/>')
text(1154, BOT_Y + 26, "SMTP", 8, None, "#333333")
for cx in (190, 410, 1030):
    emit(f'<line x1="{cx}" y1="{BUS_Y}" x2="{cx}" y2="{BOT_Y}" stroke="{C_DARK}" stroke-width="1.2" stroke-dasharray="4,3"/>')

cylinder(340, 930, 140, DATA, ["moderation-db", "PostgreSQL 18"])
emit(f'<line x1="410" y1="{BOT_Y + 64}" x2="410" y2="923" stroke="{C_DARK}" stroke-width="1.3"/>')
cylinder(960, 930, 140, DATA, ["email-db", "PostgreSQL 18"])
emit(f'<line x1="1030" y1="{BOT_Y + 64}" x2="1030" y2="923" stroke="{C_DARK}" stroke-width="1.3"/>')

cylinder(50, 930, 180, CACHE, ["redis (Redis 7)", "DB0 WS · DB1 Rate Limit / Lista Negra", "DB2 caché geoespacial"], new=True, h=60, size=8.6)
emit(f'<line x1="135" y1="{BOT_Y + 64}" x2="135" y2="923" stroke="{C_DARK}" stroke-width="1.3"/>')

# WS: api-gateway -> realtime (ticket + upgrade).
path(f"M {gx},206 L 18,206 L 18,{BOT_Y + 32} L 37,{BOT_Y + 32}", C_WS, 1.6)
emit('<rect x="6" y="420" width="16" height="140" fill="#ffffff"/>')
label(17, 490, "Proxy WS (Ticket + Upgrade)", "#15803d", 8.8, rotate=-90)
# Seguridad: auth revoca la sesion (sid) en Redis.
path(f"M 40,{SVC_Y + 44} L 29,{SVC_Y + 44} L 29,972 L 47,972", C_SEC, 1.6, "5,3")
emit('<rect x="21" y="620" width="16" height="110" fill="#ffffff"/>')
label(32, 675, "Revocar Sesión (sid)", C_SEC, 8.2, rotate=-90)
# Seguridad: api-gateway consulta Rate Limit y Lista Negra en Redis.
path(f"M {gx + gw},214 L 1462,214 L 1462,1120 L 140,1120 L 140,1000", C_SEC, 1.6, "5,3")
emit('<rect x="520" y="1110" width="360" height="16" fill="#ffffff"/>')
label(700, 1122, "RESP (Token Bucket Rate Limit y Lista Negra JWT, DB1)", C_SEC, 8.8)
# P&S 2: Cache-Aside de messages en Redis DB 2.
path(f"M {SLOTS[1] - 100},{SVC_Y + 50} L 262,{SVC_Y + 50} L 262,955 L 233,955", C_CACHE, 1.6, "6,3")
emit('<rect x="254" y="640" width="16" height="132" fill="#ffffff"/>')
label(265, 706, "RESP Cache-Aside (DB 2)", C_CACHE, 8.4, rotate=-90)

# --- Leyenda ----------------------------------------------------------------
LX, LY = 1110, 884
emit(f'<rect x="{LX}" y="{LY}" width="340" height="226" fill="#ffffff" stroke="#000000" stroke-width="1.1"/>')
text(LX + 14, LY + 20, "Conectores (Prototipo 4)", 11, 700, anchor="start")
legend = [
    (C_HTTPS, None, "HTTPS (TLS 1.2/1.3 Externo)"),
    (C_HTTP, None, "HTTP Interno (REST y GraphQL)"),
    (C_REST, None, "REST (HTTP Interno)"),
    (C_GQL, None, "GraphQL (HTTP Interno)"),
    (C_WS, None, "WSS (TLS Externo) / WS (Interno)"),
    (C_SEC, "4,3", "Seguridad Redis (Rate Limit / Lista Negra)"),
    (C_CACHE, "6,3", "Cache-Aside RESP (Redis DB 2)"),
    (C_REG, "5,3", "Registro / healthcheck / lb:// (Consul)"),
    (C_WAL, None, "Replicación WAL primario → Hot Spare"),
    (C_DARK, "4,3", "Conector Broker (AMQP)"),
    (C_DARK, None, "Conector Base de Datos / Almacenamiento"),
]
for i, (color, dash, name) in enumerate(legend):
    y = LY + 40 + i * 15.5
    da = f' stroke-dasharray="{dash}"' if dash else ""
    arrow = "" if name.startswith("Conector") else f' marker-end="url(#arr-{color[1:]})"'
    emit(f'<line x1="{LX + 14}" y1="{y}" x2="{LX + 80}" y2="{y}" stroke="{color}" stroke-width="1.8"{da}{arrow}/>')
    text(LX + 92, y + 3.5, name, 9, anchor="start")
cb_tag(LX + 47, LY + 207)
text(LX + 92, LY + 216, "Circuit Breaker en el conector (→ fallback 503)", 9, anchor="start")
badge(LX + 268, LY + 8)
text(LX + 292, LY + 17, "nuevo en P4", 8, anchor="start")

emit('</svg>')

target = Path(__file__).resolve().parents[1] / "p4" / "C&C View P4.svg"
target.parent.mkdir(parents=True, exist_ok=True)
target.write_text("\n".join(out) + "\n", encoding="utf-8")
print(f"Generado {target.relative_to(Path(__file__).resolve().parents[3])}")
