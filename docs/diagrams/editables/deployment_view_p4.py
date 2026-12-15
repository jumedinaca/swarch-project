#!/usr/bin/env python3
"""
Generador de la Vista de Despliegue P4 de GeoPicto.

Reproduce el estilo visual de docs/diagrams/p3/Deployment View P3.svg
(mismas formas, colores y convenciones) y agrega la topologia de P4:

  - P&S 1  Load Balancer  : reverse-proxy (LB L7) -> gateway-1 / gateway-2
  - Rel 1  Replication    : auth-db / messages-db primary + replica (Hot Spare)
  - Rel 2  Service Disc.  : consul en gateway_net
  - Rel 3  Cluster        : auth-1/2, messages-1/2, network-1/2,
                            rabbitmq-1/2/3 + rabbitmq-lb (HAProxy)
  - P&S 2  Cache-Aside    : messages-1/2 conectados a redis_net

Uso (desde la raiz del repo):
    python3 docs/diagrams/editables/deployment_view_p4.py

Salida: docs/diagrams/p4/Deployment View P4.svg

Para ajustar nombres o puertos cuando se integren las ramas, editar las
tablas EDGE, SERVICE_ROWS y BROKER_NODES de abajo y volver a ejecutar.
"""
from pathlib import Path

# ---------------------------------------------------------------------------
# Paleta (identica a P3)
# ---------------------------------------------------------------------------
PRESENTATION = ("#f8cecc", "#b85450")
GATEWAY = ("#e1d5e7", "#9673a6")
LOGIC = ("#dae8fc", "#6c8ebf")
PROXY = ("#ffe6cc", "#d79b00")
MAIL = ("#f5f5f5", "#666666")
DATA = ("#d5e8d4", "#82b366", "#e6f4e5")
CACHE = ("#ffe6cc", "#d79b00", "#fff2e0")
NEW_BADGE = ("#0f766e", "#ffffff")

# ---------------------------------------------------------------------------
# Geometria
# ---------------------------------------------------------------------------
W = 1520
ART_X, ART_W, ART_H = 34, 146, 44          # artefactos de la izquierda
SVC_X, CW, CH = 324, 232, 46               # contenedores de servicios
DATA_X = 778                               # contenedores de datos
RART_X = 1330                              # artefactos de datos (derecha)
HOST_X, HOST_W = 270, 950
REPLICA_GAP = 56                           # distancia entre replicas apiladas

out: list[str] = []


def emit(s: str) -> None:
    out.append(s)


def esc(t: str) -> str:
    return t.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def text(x, y, t, size=9.0, weight=None, fill="#111111", anchor=None):
    a = f' font-weight="{weight}"' if weight else ""
    b = f' text-anchor="{anchor}"' if anchor else ""
    emit(f'<text x="{x:g}" y="{y:g}" font-size="{size}"{a} fill="{fill}"{b}>{esc(t)}</text>')


def badge(x, y):
    """Marca de elemento nuevo en P4."""
    emit(f'<rect x="{x}" y="{y}" width="20" height="11" rx="3" fill="{NEW_BADGE[0]}"/>')
    text(x + 10, y + 8.5, "P4", 7.5, 700, NEW_BADGE[1], "middle")


def container(x, y, name, runtime, port, port_side="left", new=False, w=CW):
    """Cubo de contenedor con su entorno de ejecucion (estilo P3)."""
    f, s = GATEWAY
    emit(f'<polygon points="{x},{y} {x+8},{y-8} {x+w+8},{y-8} {x+w},{y}" fill="#efe8f4" stroke="{s}" stroke-width="1.1"/>')
    emit(f'<polygon points="{x+w},{y} {x+w+8},{y-8} {x+w+8},{y+CH-8} {x+w},{y+CH}" fill="#cbb8d9" stroke="{s}" stroke-width="1.1"/>')
    emit(f'<rect x="{x}" y="{y}" width="{w}" height="{CH}" fill="{f}" stroke="{s}" stroke-width="1.1"/>')
    if port_side == "left":
        text(x + w - 8, y + 11.5, name, 9.2, 700, anchor="end")
    else:
        text(x + 12, y + 11.5, name, 9.2, 700, anchor="start")
    emit(f'<rect x="{x+12}" y="{y+15}" width="{w-22}" height="25" rx="7" fill="#fff2cc" stroke="#d6b656" stroke-width="1.1"/>')
    text(x + 12 + (w - 22) / 2, y + 31, runtime, 9, anchor="middle")
    if port_side == "left":
        emit(f'<rect x="{x-4}" y="{y+6}" width="8" height="8" fill="#ffffff" stroke="#444444" stroke-width="1"/>')
        text(x + 8, y + 13, port, 8, 700, "#333333")
    else:
        emit(f'<rect x="{x+w-4}" y="{y+6}" width="8" height="8" fill="#ffffff" stroke="#444444" stroke-width="1"/>')
        text(x + w - 8, y + 13, port, 8, 700, "#333333", "end")
    if new:
        # La marca va sobre el borde superior izquierdo del cubo.
        badge(x + w - 70 if port_side == "right" else x + 40, y - 6)
    return (x, y)


def artifact(x, y, lines, colors, w=ART_W, new=False):
    f, s = colors
    emit(f'<rect x="{x}" y="{y}" width="{w}" height="{ART_H}" fill="{f}" stroke="{s}" stroke-width="1.2"/>')
    emit(f'<rect x="{x-6}" y="{y+7}" width="12" height="7" fill="{f}" stroke="{s}" stroke-width="1.1"/>')
    emit(f'<rect x="{x-6}" y="{y+20}" width="12" height="7" fill="{f}" stroke="{s}" stroke-width="1.1"/>')
    cx = x + w / 2
    if len(lines) == 1:
        text(cx, y + 24.4, lines[0], 9.8, anchor="middle")
    else:
        text(cx, y + 18, lines[0], 9.6, anchor="middle")
        text(cx, y + 30.8, lines[1], 9.4, anchor="middle")
    if new:
        badge(x + w - 22, y + 3)


def cylinder(x, y, label, colors, w=126, new=False):
    f, s, top = colors
    emit(f'<path d="M {x},{y} L {x},{y+36} A {w/2},6 0 0,0 {x+w},{y+36} L {x+w},{y} Z" fill="{f}" stroke="{s}" stroke-width="1.2"/>')
    emit(f'<ellipse cx="{x+w/2}" cy="{y}" rx="{w/2}" ry="6" fill="{top}" stroke="{s}" stroke-width="1.2"/>')
    text(x + w / 2, y + 22.9, label, 9.8, anchor="middle")
    if new:
        badge(x + w - 24, y + 8)


def deploy(x1, y1, x2, y2):
    emit(f'<line x1="{x1}" y1="{y1}" x2="{x2}" y2="{y2}" stroke="#15803d" stroke-width="1.4" '
         f'stroke-dasharray="3,2" marker-end="url(#arrow-green)"/>')


def net_box(x, y, w, h, label, fill="#fef2f2", stroke="#dc2626", label_fill="#991b1b"):
    emit(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" fill="{fill}" fill-opacity="0.28" '
         f'stroke="{stroke}" stroke-width="1.2" stroke-dasharray="4,3"/>')
    text(x + w - 5, y + 12, label, 8.3, 700, label_fill, "end")


# ---------------------------------------------------------------------------
# Inventario P4
# ---------------------------------------------------------------------------
# Filas de servicios: (artefacto, colores, [contenedores], runtime, red de datos,
#                      [contenedores de datos (nombre, runtime, puerto, nuevo)],
#                      artefacto de datos (etiqueta, colores) | None, en redis_net)
SERVICE_ROWS = [
    dict(art=["auth"], col=LOGIC, svcs=["auth-1", "auth-2"], rt="Python 3.13 / FastAPI",
         net="auth_db_net (internal: true)",
         data=[("auth-db-primary", "PostgreSQL 18 (primario)", "5432", False),
               ("auth-db-replica", "PostgreSQL 18 (Hot Spare)", "5432", True)],
         dart=[("auth-db", DATA)], wal=True, redis=True, new_svc=True, broker=True),
    dict(art=["messages"], col=LOGIC, svcs=["messages-1", "messages-2"],
         rt="Go 1.27 · Cache-Aside · GeoJSON",
         net="messages_db_net (internal: true)",
         data=[("messages-db-primary", "PostgreSQL 18 + PostGIS (primario)", "5432", False),
               ("messages-db-replica", "PostgreSQL 18 + PostGIS (Hot Spare)", "5432", True)],
         dart=[("messages-db", DATA)], wal=True, redis=True, new_svc=True, broker=True),
    dict(art=["network"], col=LOGIC, svcs=["network-1", "network-2"], rt="Python 3.13 / Strawberry",
         net="network_db_net (internal: true)",
         data=[("network-db", "MongoDB 8", "27017", False)],
         dart=[("network-db", DATA)], redis=False, new_svc=True, broker=True),
    dict(art=["profile"], col=LOGIC, svcs=["profile"], rt="Python 3.13 / FastAPI",
         net="profile_data_net (internal: true)",
         data=[("profile-db", "PostgreSQL 18", "5432", False),
               ("minio", "Almacenamiento MinIO S3", "9000", False)],
         dart=[("profile-db", DATA), ("minio", DATA)], redis=False, broker=True),
    dict(art=["rating"], col=LOGIC, svcs=["rating"], rt="Entorno Go 1.27",
         net="rating_db_net (internal: true)",
         data=[("rating-db", "PostgreSQL 18", "5432", False)],
         dart=[("rating-db", DATA)], redis=False, broker=True),
    dict(art=["reputation"], col=LOGIC, svcs=["reputation"], rt="Entorno Go 1.27",
         net="reputation_db_net (internal: true)",
         data=[("reputation-db", "PostgreSQL 18", "5432", False)],
         dart=[("reputation-db", DATA)], redis=False, broker=True),
    dict(art=["realtime"], col=LOGIC, svcs=["socket-gateway"], rt="Elixir 1.18 / OTP Bandit",
         net=None, data=[], dart=[], redis=True, broker=True),
    # Las dos siguientes no estan en gateway_net (no reciben trafico del gateway).
    dict(art=["moderation"], col=LOGIC, svcs=["moderation"], rt="Python 3.13 / FastAPI",
         net="moderation_db_net (internal: true)",
         data=[("moderation-db", "PostgreSQL 18", "5432", False)],
         dart=[("moderation-db", DATA)], redis=False, broker=True, no_gw=True),
    dict(art=["email"], col=LOGIC, svcs=["email"], rt="Python 3.13 / FastAPI",
         net="email_data_net (internal: true)",
         data=[("email-db", "PostgreSQL 18", "5432", False),
               ("mailpit", "Mailpit SMTP (:1025, interno)", "1025", False)],
         dart=[("email-db", DATA), ("mailpit", MAIL)], redis=False, broker=True, no_gw=True),
]

BROKER_NODES = [
    ("rabbitmq-1", "RabbitMQ 4 (Quorum / Raft)", "5672", False),
    ("rabbitmq-2", "RabbitMQ 4 (Quorum / Raft)", "5672", True),
    ("rabbitmq-3", "RabbitMQ 4 (Quorum / Raft)", "5672", True),
]


def count_containers() -> int:
    n = 4  # reverse-proxy, frontend, profile-web, consul
    n += 2  # gateway-1/2
    n += len(BROKER_NODES) + 1  # + rabbitmq-lb
    n += 1  # redis
    for r in SERVICE_ROWS:
        n += len(r["svcs"]) + len(r["data"])
    return n


# ---------------------------------------------------------------------------
# Layout vertical
# ---------------------------------------------------------------------------
HOST_Y = 236
EDGE_Y = HOST_Y + 40
y = EDGE_Y + 34                 # primer contenedor de edge_net
pos = {}                         # nombre -> y del rect del contenedor
for name in ["reverse-proxy", "frontend", "profile-web"]:
    pos[name] = y
    y += 70
GW_FRAME_Y = y - 8
pos["gateway-1"] = y + 16
pos["gateway-2"] = y + 16 + REPLICA_GAP
GW_FRAME_BOTTOM = pos["gateway-2"] + CH + 10
EDGE_BOTTOM = GW_FRAME_BOTTOM + 10
GW_NET_Y = GW_FRAME_Y - 12
pos["consul"] = EDGE_BOTTOM + 30
y = pos["consul"] + CH + 22

rows_layout = []
for r in SERVICE_ROWS:
    nstack = max(len(r["svcs"]), len(r["data"]), 1)
    h = 20 + CH + (nstack - 1) * (REPLICA_GAP + 2) + 12
    if r["net"] is None:
        h = CH + 24
    rows_layout.append((r, y, h))
    for i, s in enumerate(r["svcs"]):
        pos[s] = y + 20 + i * (REPLICA_GAP + 2)
    for i, d in enumerate(r["data"]):
        pos[d[0]] = y + 20 + i * (REPLICA_GAP + 2)
    y += h + 10
    if r["art"][0] == "realtime":
        GW_NET_BOTTOM = y - 4
HOST_H = y - HOST_Y + 20
H = HOST_Y + HOST_H + 24

# ---------------------------------------------------------------------------
# Dibujo
# ---------------------------------------------------------------------------
emit(f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {W} {H}" width="{W}px" height="{H}px" '
     f'font-family="Helvetica, Arial, sans-serif">')
emit('<!-- GENERADO por docs/diagrams/editables/deployment_view_p4.py: no editar a mano, '
     'editar el script y regenerar. -->')
emit('<rect width="100%" height="100%" fill="#ffffff"/>')
emit("""<defs>
  <marker id="arrow-green" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto">
    <path d="M 0 1 L 10 5 L 0 9 z" fill="#15803d"/>
  </marker>
  <marker id="arrow-purple" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto">
    <path d="M 0 1 L 10 5 L 0 9 z" fill="#7e22ce"/>
  </marker>
  <marker id="arrow-gray" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto">
    <path d="M 0 1 L 10 5 L 0 9 z" fill="#475569"/>
  </marker>
  <marker id="arrow-blue" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto">
    <path d="M 0 1 L 10 5 L 0 9 z" fill="#1d4ed8"/>
  </marker>
</defs>""")

# Titulo
emit('<rect x="24" y="20" width="302" height="30" fill="#ffffff" stroke="#000000" stroke-width="1.2"/>')
text(175, 39, "Vista de Despliegue - GeoPicto (Prototipo 4)", 13, anchor="middle", fill="#000000")

# --- Convencion -------------------------------------------------------------
LX, LY = 910, 16
emit(f'<rect x="{LX}" y="{LY}" width="588" height="208" rx="22" fill="#ffffff" stroke="#333333" stroke-width="1.2"/>')
text(1204, 34, "Convención", 11.5, 700, "#111111", "middle")
emit('<polygon points="930,52 935,47 975,47 970,52" fill="#f8fafc" stroke="#333333" stroke-width="1.0"/>'
     '<polygon points="970,52 975,47 975,67 970,72" fill="#e2e8f0" stroke="#333333" stroke-width="1.0"/>'
     '<rect x="930" y="52" width="40" height="20" fill="#ffffff" stroke="#333333" stroke-width="1.0"/>')
text(980, 65, "Nodo (Dispositivo)", 8.6)
emit('<polygon points="1072,52 1077,47 1117,47 1112,52" fill="#efe8f4" stroke="#9673a6" stroke-width="1.0"/>'
     '<polygon points="1112,52 1117,47 1117,67 1112,72" fill="#cbb8d9" stroke="#9673a6" stroke-width="1.0"/>'
     '<rect x="1072" y="52" width="40" height="20" fill="#e1d5e7" stroke="#9673a6" stroke-width="1.0"/>')
text(1124, 65, "Contenedor", 8.8)
emit('<rect x="1202" y="50" width="48" height="20" rx="6" fill="#fff2cc" stroke="#d6b656" stroke-width="1.0"/>')
text(1256, 58.5, "Entorno de", 8.8); text(1256, 68.5, "Ejecución", 8.8)
emit('<line x1="1340" y1="60" x2="1384" y2="60" stroke="#15803d" stroke-width="1.4" stroke-dasharray="4,2" marker-end="url(#arrow-green)"/>')
text(1392, 63.5, "Desplegado en", 8.8)
emit('<rect x="930" y="84" width="42" height="20" fill="#ecfdf5" stroke="#059669" stroke-width="1.3" stroke-dasharray="3,2"/>')
text(978, 92.5, "Red Puente Perimetral", 8.3); text(978, 102.5, "(edge_net)", 8.3)
emit('<rect x="1084" y="84" width="40" height="20" fill="#fef2f2" stroke="#dc2626" stroke-width="1.3" stroke-dasharray="3,2"/>')
text(1130, 92.5, "Redes Privadas Internas", 8.3); text(1130, 102.5, "(tonos cálidos)", 8.3)
emit('<rect x="1246" y="89" width="10" height="10" fill="#111111"/>')
text(1261, 97.5, "#### Puerto Expuesto", 8.5)
emit('<rect x="1372" y="89" width="10" height="10" fill="#ffffff" stroke="#555555" stroke-width="1.0"/>')
text(1387, 97.5, "#### Puerto Interno", 8.5)
for lx, colors, label in [(936, PRESENTATION, "Elementos de presentación"),
                          (1126, GATEWAY, "Gateway / Broker / Registro"),
                          (1316, LOGIC, "Elementos lógicos")]:
    f, s = colors
    emit(f'<rect x="{lx}" y="116" width="44" height="24" fill="{f}" stroke="{s}" stroke-width="1.2"/>'
         f'<rect x="{lx-6}" y="122" width="11" height="6" fill="{f}" stroke="{s}" stroke-width="1.1"/>'
         f'<rect x="{lx-6}" y="131" width="11" height="6" fill="{f}" stroke="{s}" stroke-width="1.1"/>')
    text(lx + 52, 131.5, label, 9.0)
emit('<path d="M 938,157 L 938,172 A 18.0,5.5 0 0,0 974,172 L 974,157 Z" fill="#d5e8d4" stroke="#82b366" stroke-width="1.2"/>'
     '<ellipse cx="956.0" cy="157" rx="18.0" ry="5.5" fill="#e6f4e5" stroke="#82b366" stroke-width="1.2"/>')
text(988, 168.5, "Elementos de datos", 9.0)
emit('<path d="M 1128,157 L 1128,172 A 18.0,5.5 0 0,0 1164,172 L 1164,157 Z" fill="#ffe6cc" stroke="#d79b00" stroke-width="1.2"/>'
     '<ellipse cx="1146.0" cy="157" rx="18.0" ry="5.5" fill="#fff2e0" stroke="#d79b00" stroke-width="1.2"/>')
text(1178, 168.5, "Caché en memoria", 9.0)
f, s = PROXY
emit(f'<rect x="1316" y="152" width="44" height="24" fill="{f}" stroke="{s}" stroke-width="1.2"/>'
     f'<rect x="1310" y="158" width="11" height="6" fill="{f}" stroke="{s}" stroke-width="1.1"/>'
     f'<rect x="1310" y="167" width="11" height="6" fill="{f}" stroke="{s}" stroke-width="1.1"/>')
text(1368, 168.5, "Proxy inverso / balanceador", 9.0)
# Fila P4
badge(944, 193)
text(988, 202, "Elemento nuevo en P4", 9.0)
emit('<line x1="1124" y1="198" x2="1166" y2="198" stroke="#1d4ed8" stroke-width="1.6" marker-end="url(#arrow-blue)"/>')
text(1178, 194, "Replicación WAL", 9.0); text(1178, 205, "(Hot Spare)", 9.0)
emit('<rect x="1312" y="190" width="48" height="18" rx="4" fill="#f0f9ff" stroke="#0369a1" stroke-width="1.2" stroke-dasharray="6,2"/>')
text(1368, 194, "Clúster activo-activo /", 9.0); text(1368, 205, "pool balanceado", 9.0)

# --- Dispositivo cliente y red no confiable (igual que P3) -----------------
emit('<polygon points="340,42 352,30 672,30 660,42" fill="#f8fafc" stroke="#111111" stroke-width="1.3"/>'
     '<polygon points="660,42 672,30 672,106 660,118" fill="#e2e8f0" stroke="#111111" stroke-width="1.3"/>'
     '<rect x="340" y="42" width="320" height="76" fill="#ffffff" stroke="#111111" stroke-width="1.3"/>')
text(354, 60, "<<dispositivo>> Dispositivo Cliente", 10.8, 700)
emit('<rect x="356" y="70" width="288" height="34" rx="7" fill="#fff2cc" stroke="#d6b656" stroke-width="1.1"/>')
text(500, 91, "Android OS (APK + CA) / Navegador Web", 9.4, anchor="middle")
artifact(34, 66, ["geopicto-mobile", "(APK Nativo)"], PRESENTATION)
deploy(180, 88, 353, 88)
emit('<line x1="366" y1="118" x2="366" y2="132" stroke="#7e22ce" stroke-width="1.6"/>')
emit('<rect x="230" y="132" width="272" height="52" rx="4" fill="#faf5ff" stroke="#a855f7" stroke-width="1.1"/>')
text(366, 147, "Red No Confiable (Internet — Escenario S1)", 9.2, 700, anchor="middle")
text(366, 162, "HTTPS / WSS (:443, TLS 1.2/1.3)", 8.8, 700, "#6b21a8", "middle")
text(366, 176, "HTTP (:80 → Redirección 301 a HTTPS)", 8.5, fill="#475569", anchor="middle")
rp = pos["reverse-proxy"]
emit(f'<path d="M 230,158 L 212,158 L 212,{rp+11} L 263,{rp+11}" fill="none" stroke="#7e22ce" stroke-width="1.8" marker-end="url(#arrow-purple)"/>')
emit(f'<path d="M 212,{rp-11} L 263,{rp-11}" fill="none" stroke="#475569" stroke-width="1.3" stroke-dasharray="3,2" marker-end="url(#arrow-gray)"/>')

# --- Host --------------------------------------------------------------------
hx, hy, hw, hh = HOST_X, HOST_Y, HOST_W, HOST_H
emit(f'<polygon points="{hx},{hy} {hx+16},{hy-16} {hx+hw+16},{hy-16} {hx+hw},{hy}" fill="#f8fafc" stroke="#111111" stroke-width="1.4"/>')
emit(f'<polygon points="{hx+hw},{hy} {hx+hw+16},{hy-16} {hx+hw+16},{hy+hh-16} {hx+hw},{hy+hh}" fill="#e2e8f0" stroke="#111111" stroke-width="1.4"/>')
emit(f'<rect x="{hx}" y="{hy}" width="{hw}" height="{hh}" fill="#ffffff" stroke="#111111" stroke-width="1.4"/>')
text(hx + 14, hy + 18, f"<<dispositivo>> Máquina Servidor Host (Docker Engine y Compose — {count_containers()} contenedores)", 11.5, 700)

# --- Redes de datos (fondo) ----------------------------------------------------
for r, ry, rh in rows_layout:
    if r["net"]:
        net_box(308, ry, 888, rh, r["net"])

# --- broker_net ---------------------------------------------------------------
BRK_TOP = EDGE_Y - 6
BRK_RIGHT_BOTTOM = BRK_TOP + 24 + 3 * 52 + 112
first_row_y = rows_layout[0][1]
last_row = rows_layout[-1]
BRK_BOTTOM = last_row[1] + last_row[2] - 6
emit(f'<polygon points="716,{BRK_TOP} 1060,{BRK_TOP} 1060,{BRK_RIGHT_BOTTOM} 746,{BRK_RIGHT_BOTTOM} '
     f'746,{first_row_y-12} 576,{first_row_y-12} 576,{BRK_BOTTOM} 314,{BRK_BOTTOM} 314,{first_row_y-22} '
     f'716,{first_row_y-22}" fill="#fef3c7" fill-opacity="0.26" stroke="#92400e" stroke-width="1.6" stroke-dasharray="7,3"/>')
text(888, BRK_TOP + 14, "broker_net (internal: true — RabbitMQ AMQP)", 9.5, 700, "#78350f", "middle")
text(322, BRK_BOTTOM - 6, "broker_net (internal: true)", 9, 700, "#78350f")

# Cluster RabbitMQ
cl_y = BRK_TOP + 24
emit(f'<rect x="760" y="{cl_y}" width="292" height="{3*52+30}" rx="6" fill="#f0f9ff" fill-opacity="0.55" '
     f'stroke="#0369a1" stroke-width="1.2" stroke-dasharray="6,2"/>')
text(906, cl_y + 3 * 52 + 25, "Clúster RabbitMQ (3 nodos, Quorum Queues, Raft)", 8.2, 700, "#075985", "middle")
by = cl_y + 16
for i, (n, rt, p, new) in enumerate(BROKER_NODES):
    pos[n] = by + i * 52
    container(DATA_X, pos[n], n, rt, p, "right", new)
# Balanceador TCP del broker
pos["rabbitmq-lb"] = cl_y + 3 * 52 + 50
container(DATA_X, pos["rabbitmq-lb"], "rabbitmq-lb (alias rabbitmq)", "HAProxy TCP :5672 → nodos", "5672", "right", True)
# Artefactos del broker
artifact(1320, cl_y + 40, ["broker", "(RabbitMQ ×3)"], GATEWAY)
for n in [b[0] for b in BROKER_NODES]:
    deploy(1320, cl_y + 62, 1003, pos[n] + 26.5)
artifact(1320, pos["rabbitmq-lb"] + 1, ["broker-lb", "(HAProxy)"], PROXY, new=True)
deploy(1320, pos["rabbitmq-lb"] + 23, 1003, pos["rabbitmq-lb"] + 26.5)

# --- redis_net (caja del contenedor redis) -------------------------------------
RED_Y = BRK_RIGHT_BOTTOM + 14
pos["redis"] = RED_Y + 12
emit(f'<rect x="766" y="{RED_Y}" width="292" height="80" fill="#fff7ed" fill-opacity="0.42" stroke="#f97316" stroke-width="1.8" stroke-dasharray="4,2"/>')
text(912, RED_Y + 74, "redis_net (internal: true — gateway, auth, messages, socket-gateway)", 7.9, 700, "#ea580c", "middle")
container(DATA_X, pos["redis"], "redis", "Redis 7 (WS / RateLimit / JWT / Caché geo)", "6379", "right")
cylinder(1330, pos["redis"] - 2, "redis", CACHE)
deploy(1330, pos["redis"] + 20, 1003, pos["redis"] + 26.5)

# --- gateway_net -----------------------------------------------------------------
emit(f'<rect x="296" y="{GW_NET_Y}" width="292" height="{GW_NET_BOTTOM-GW_NET_Y}" fill="#fdf2f8" fill-opacity="0.22" '
     f'stroke="#be185d" stroke-width="1.6" stroke-dasharray="5,3"/>')
text(580, EDGE_BOTTOM + 14, "gateway_net (internal: true)", 9.5, 700, "#9d174d", "end")

# --- edge_net --------------------------------------------------------------------
emit(f'<rect x="302" y="{EDGE_Y}" width="280" height="{EDGE_BOTTOM-EDGE_Y}" fill="#ecfdf5" fill-opacity="0.40" '
     f'stroke="#059669" stroke-width="1.5" stroke-dasharray="5,3"/>')
text(442, EDGE_Y + 15, "edge_net (Red Puente Perimetral)", 9.8, 700, "#047857", "middle")

# Pool gateway_cluster
emit(f'<rect x="312" y="{GW_FRAME_Y}" width="264" height="{GW_FRAME_BOTTOM-GW_FRAME_Y}" rx="5" fill="#f0f9ff" '
     f'fill-opacity="0.55" stroke="#0369a1" stroke-width="1.2" stroke-dasharray="6,2"/>')
text(318, GW_FRAME_Y + 11, "upstream gateway_cluster — least_conn · keepalive 64", 8.0, 700, "#075985")

# Puertos expuestos 80/443
emit(f'<rect x="265" y="{rp-16}" width="10" height="10" fill="#111111"/>')
text(261, rp - 19, "80", 9, 700, anchor="end")
emit(f'<line x1="275" y1="{rp-11}" x2="320" y2="{rp+10}" stroke="#333333" stroke-width="1.1" stroke-dasharray="2,2"/>')
emit(f'<rect x="265" y="{rp+6}" width="10" height="10" fill="#111111"/>')
text(261, rp + 4, "443", 9, 700, "#6b21a8", "end")
emit(f'<line x1="275" y1="{rp+11}" x2="320" y2="{rp+10}" stroke="#333333" stroke-width="1.1" stroke-dasharray="2,2"/>')

# Contenedores del borde
EDGE = [
    ("reverse-proxy", ["reverse-proxy"], PROXY, "NGINX TLS / LB L7 (least_conn)", "80/443"),
    ("frontend", ["geopicto-mobile-web", "(SPA Web)"], PRESENTATION, "NGINX SPA Estática", "80"),
    ("profile-web", ["geopicto-web", "(SSR)"], PRESENTATION, "Node.js / Next.js 16", "3000"),
]
for name, art, colors, rt, port in EDGE:
    yy = pos[name]
    artifact(ART_X, yy - 2, art, colors)
    container(SVC_X, yy, name, rt, port)
    deploy(180, yy + 26, 333, yy + 27.5)

# Replicas del gateway
gw_mid = (pos["gateway-1"] + pos["gateway-2"]) / 2
artifact(ART_X, gw_mid + 1, ["api-gateway"], GATEWAY)
for i, n in enumerate(["gateway-1", "gateway-2"]):
    container(SVC_X, pos[n], n, "Spring GW (LB / CB / RateLimit / JWT)", "8080", new=(i == 1))
    deploy(180, gw_mid + 23, 333, pos[n] + 27.5)

# Consul
artifact(ART_X, pos["consul"] - 2, ["service-registry", "(Consul)"], GATEWAY, new=True)
container(SVC_X, pos["consul"], "consul", "Consul 1.20 (Registro + Healthchecks)", "8500", new=True)
deploy(180, pos["consul"] + 20, 333, pos["consul"] + 27.5)

# Filas de servicios
for r, ry, rh in rows_layout:
    svcs = r["svcs"]
    first, last = pos[svcs[0]], pos[svcs[-1]]
    mid = (first + last) / 2
    artifact(ART_X, mid - 2, r["art"], r["col"])
    if len(svcs) > 1:
        emit(f'<rect x="316" y="{first-12}" width="256" height="{last-first+CH+18}" rx="5" fill="#f0f9ff" '
             f'fill-opacity="0.45" stroke="#0369a1" stroke-width="1.1" stroke-dasharray="6,2"/>')
    for i, sname in enumerate(svcs):
        container(SVC_X, pos[sname], sname, r["rt"], "8080", new=(r.get("new_svc") and i > 0))
        deploy(180, mid + 20, 333, pos[sname] + 27.5)
    for d in r["data"]:
        dn, drt, dp, dnew = d
        container(DATA_X, pos[dn], dn, drt, dp, "right", dnew)
    if r.get("wal"):
        a, b = pos[r["data"][0][0]], pos[r["data"][1][0]]
        emit(f'<path d="M 1030,{a+30} L 1046,{a+30} L 1046,{b+18} L 1024,{b+18}" fill="none" stroke="#1d4ed8" '
             f'stroke-width="1.6" marker-end="url(#arrow-blue)"/>')
        text(1052, (a + b) / 2 + 22, "WAL", 8.2, 700, "#1d4ed8")
        text(1052, (a + b) / 2 + 32, "streaming", 8.2, 700, "#1d4ed8")
    # Artefactos de datos
    for i, (label, colors) in enumerate(r["dart"]):
        if colors is MAIL:
            yy = pos["mailpit"]
            artifact(1320, yy - 2, ["mailpit"], MAIL)
            deploy(1320, yy + 24, 1003, yy + 27.5)
            continue
        if r.get("wal"):
            yy = (pos[r["data"][0][0]] + pos[r["data"][1][0]]) / 2 + 4
            cylinder(RART_X, yy, label, colors)
            for d in r["data"]:
                deploy(RART_X, yy + 22, 1003, pos[d[0]] + 27.5)
        else:
            yy = pos[r["data"][i][0]] + 2
            cylinder(RART_X, yy, label, colors)
            deploy(RART_X, yy + 22, 1003, yy + 25.5)

# --- Bus redis_net -------------------------------------------------------------
taps = [pos["gateway-1"], pos["gateway-2"]]
for r in SERVICE_ROWS:
    if r["redis"]:
        taps += [pos[s] for s in r["svcs"]]
taps = [t + 23 for t in taps]
bus_y = pos["redis"] + 23
emit(f'<path d="M 766,{bus_y} L 642,{bus_y}" fill="none" stroke="#f97316" stroke-width="1.8" stroke-dasharray="4,2"/>')
emit(f'<path d="M 642,{min(taps)} L 642,{max(taps)}" fill="none" stroke="#f97316" stroke-width="1.8" stroke-dasharray="4,2"/>')
for t in taps:
    emit(f'<path d="M 642,{t} L 564,{t}" fill="none" stroke="#f97316" stroke-width="1.8" stroke-dasharray="4,2"/>')
    emit(f'<circle cx="564" cy="{t}" r="4.0" fill="#f97316"/>')
lbl_y = (pos["network-1"] + pos["profile"]) / 2 + 20
emit(f'<rect x="614" y="{lbl_y}" width="56" height="16" fill="#ffffff" stroke="#fb923c" stroke-width="1.1"/>')
text(642, lbl_y + 11.5, "redis_net", 8.2, 700, "#ea580c", "middle")

emit("</svg>")

dest = Path(__file__).resolve().parents[1] / "p4" / "Deployment View P4.svg"
dest.parent.mkdir(parents=True, exist_ok=True)
dest.write_text("\n".join(out), encoding="utf-8")
print(f"{dest} ({count_containers()} contenedores)")
