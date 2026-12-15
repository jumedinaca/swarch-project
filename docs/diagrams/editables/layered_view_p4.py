#!/usr/bin/env python3
"""
Generador de la Vista de Capas (Layered View) P4 de GeoPicto.

Reproduce el estilo de docs/diagrams/p3/Layered View P3.svg (5 tiers T1-T5,
numerados de abajo hacia arriba: T1 Datos hasta T5 Borde, con paleta de colores
y relaciones "Permitido usar" / "Permitido usar debajo") y actualiza la
arquitectura al estado integrado del Prototipo 4 (35 contenedores, 12 redes
segmentadas):

  - T5 (Borde / Proxy Inverso): reverse-proxy (Nginx) con terminacion TLS,
    endurecimiento HTTP + compresion Gzip (JSON/GeoJSON) y balanceo L7
    (upstream gateway_cluster x2, least_conn, keepalive 64, reintento solo 502).
  - T4 (Presentacion): geopicto-mobile (Expo / RN Web + APK Nativo) y
    geopicto-web (Next.js 16 SSR / BFF hacia http://gateway:8080).
  - T3 (Conexion): pool activo-activo api-gateway x2 (gateway-1, gateway-2) con
    pipeline Header Sanitizer -> JwtAuth + Blacklist (Redis DB 1) -> RateLimit
    (incl. interop-write) -> Circuit Breaker + Fallback (Resilience4j,
    TimeLimiter 3s/15s, 503 degraded) -> Service Discovery & LoadBalancer
    (Consul lb:// con cache 5s y respaldo LastKnownInstancesSupplier).
  - T2 (Logica):
      * Capas REST: auth x2, messages x2, profile, rating, reputation.
        Incluye en messages el Interoperability Adapter / Anti-Corruption Layer
        (GeoJSON RFC 7946 / CloudEvents v1.0 / RFC 9457) y el Cache-Aside
        Manager + deduplicacion CloudEvents (Redis DB 2, fail-open).
      * Capas GraphQL: network x2 (Strawberry + AMQP / HTTP broker).
      * Capas Orientadas a Eventos: moderation, email, realtime (socket-gateway).
      * Auto-registro externo en Consul (/health) mediante scripts/consul-register.sh
        para los 7 servicios enrutados (sin tocar el dominio).
  - T1 (Datos, Mensajeria y Registro):
      * BD Criticas Hot Spare (WAL Streaming): auth-db-primary -> auth-db-replica
        y messages-db-primary -> messages-db-replica (PostGIS).
      * Persistencia y Objetos: network-db, profile-db, rating-db, reputation-db,
        moderation-db, email-db, minio, mailpit.
      * Mensajeria en Cluster y Registro: Cluster RabbitMQ Quorum (rabbitmq-1/2/3
        + rabbitmq-lb HAProxy :5672/:15672) y Consul Service Registry (:8500).
      * Redis segmentado: DB 0 (WS Pub/Sub realtime), DB 1 (Rate Limit +
        Blacklist JWT en gateway x2 y auth x2), DB 2 (Cache-Aside + idempotencia
        exclusivo de messages x2).

Uso (desde la raiz del repo):
    python3 docs/diagrams/editables/layered_view_p4.py

Salida: docs/diagrams/p4/Layered View P4.svg (no editar el SVG a mano: se
regenera desde este script). Solo requiere Python 3, sin dependencias.
"""
from html import escape
from pathlib import Path

W, H = 1410, 1270

# Paleta consistente con Layered View P3, C&C View P4 y Deployment View P4
T1_FILL, T1_STROKE = "#ffe6cc", "#d79b00"
T2_FILL, T2_STROKE = "#f8cecc", "#b85450"
T3_FILL, T3_STROKE = "#e1d5e7", "#9673a6"
T4_FILL, T4_STROKE = "#dae8fc", "#6c8ebf"
T5_FILL, T5_STROKE = "#d5e8d4", "#82b366"

C_DARK = "#111111"
C_MUTED = "#374151"
C_BOX_STROKE = "#666666"
C_ORANGE = "#c2410c"
C_RED = "#dc2626"
C_BLUE = "#1d4ed8"
C_CYAN = "#0e7490"
C_AMBER = "#92400e"

out: list[str] = []


def emit(s: str) -> None:
    out.append(s)


def box(
    x: float,
    y: float,
    w: float,
    h: float,
    lines: list[tuple[str, float, str, str]],
    fill: str = "#ffffff",
    stroke: str = C_BOX_STROKE,
    stroke_w: float = 1.0,
    rx: float = 0,
) -> None:
    rx_attr = f' rx="{rx}"' if rx else ""
    emit(
        f'<rect x="{x}" y="{y}" width="{w}" height="{h}"{rx_attr} '
        f'fill="{fill}" stroke="{stroke}" stroke-width="{stroke_w}"/>'
    )

    # Centrado vertical de lineas
    line_heights = [fs * 1.32 for _, fs, _, _ in lines]
    total_h = sum(line_heights)
    start_y = y + (h - total_h) / 2.0
    cur_y = start_y
    cx = x + w / 2.0
    for text, fs, fw, color in lines:
        cur_y += fs * 1.02
        emit(
            f'<text x="{cx:.1f}" y="{cur_y:.1f}" font-size="{fs}" '
            f'font-weight="{fw}" fill="{color}" text-anchor="middle">'
            f"{escape(text)}</text>"
        )
        cur_y += fs * 0.30


def arrow_line(
    x1: float,
    y1: float,
    x2: float,
    y2: float,
    stroke: str = C_DARK,
    sw: float = 1.1,
    dash: str | None = "3,2",
    marker: str = "arrow-sm",
) -> None:
    d_attr = f' stroke-dasharray="{dash}"' if dash else ""
    emit(
        f'<line x1="{x1}" y1="{y1}" x2="{x2}" y2="{y2}" stroke="{stroke}" '
        f'stroke-width="{sw}"{d_attr} marker-end="url(#{marker})"/>'
    )


def arrow_path(
    d: str,
    stroke: str = C_DARK,
    sw: float = 1.1,
    dash: str | None = "3,2",
    marker: str = "arrow-sm",
) -> None:
    d_attr = f' stroke-dasharray="{dash}"' if dash else ""
    emit(
        f'<path d="{d}" fill="none" stroke="{stroke}" stroke-width="{sw}"'
        f'{d_attr} marker-end="url(#{marker})"/>'
    )


def build_svg() -> str:
    out.clear()
    emit(
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {W} {H}" '
        f'width="{W}px" height="{H}px" font-family="Helvetica, Arial, sans-serif">'
    )
    emit('<rect width="100%" height="100%" fill="#ffffff"/>')
    emit("<defs>")
    emit(
        '  <marker id="arrow-md" viewBox="0 0 10 10" refX="8" refY="5" '
        'markerWidth="7" markerHeight="7" orient="auto">'
        '<path d="M 0 1 L 10 5 L 0 9 z" fill="#111111"/></marker>'
    )
    emit(
        '  <marker id="arrow-sm" viewBox="0 0 10 10" refX="8" refY="5" '
        'markerWidth="6" markerHeight="6" orient="auto">'
        '<path d="M 0 1 L 10 5 L 0 9 z" fill="#111111"/></marker>'
    )
    emit(
        '  <marker id="arrow-red" viewBox="0 0 10 10" refX="8" refY="5" '
        'markerWidth="7" markerHeight="7" orient="auto">'
        '<path d="M 0 1 L 10 5 L 0 9 z" fill="#dc2626"/></marker>'
    )
    emit(
        '  <marker id="arrow-orange" viewBox="0 0 10 10" refX="8" refY="5" '
        'markerWidth="7" markerHeight="7" orient="auto">'
        '<path d="M 0 1 L 10 5 L 0 9 z" fill="#c2410c"/></marker>'
    )
    emit("</defs>")

    # Marco exterior y titulo
    emit(
        f'<rect x="18" y="18" width="{W - 36}" height="{H - 36}" '
        f'fill="#ffffff" stroke="#000000" stroke-width="1.2"/>'
    )
    emit(
        '<rect x="34" y="30" width="316" height="28" fill="#ffffff" '
        'stroke="#000000" stroke-width="1.1"/>'
    )
    emit(
        '<text x="192" y="48" font-size="13" font-weight="700" fill="#000000" '
        'text-anchor="middle">Vista de Capas - GeoPicto (Prototipo 4)</text>'
    )

    # =========================================================================
    # T5: Borde / Proxy Inverso (centrado en x=645)
    # =========================================================================
    emit("<!-- ================= T5: Borde / Proxy Inverso ================= -->")
    emit(
        '<text x="386" y="54" font-size="12" font-weight="700" fill="#111111" '
        'text-anchor="end">T5</text>'
    )
    emit(
        f'<rect x="402" y="34" width="494" height="176" fill="{T1_FILL}" '
        f'fill-opacity="0.45" stroke="{T1_STROKE}" stroke-width="1.3"/>'
    )
    emit(
        '<text x="412" y="51" font-size="12" font-weight="700" fill="#111111">'
        "Borde / Proxy Inverso</text>"
    )

    emit(
        f'<rect x="418" y="60" width="462" height="138" fill="#ffffff" '
        f'stroke="{T1_STROKE}" stroke-width="1.2"/>'
    )
    emit(
        f'<rect x="418" y="60" width="462" height="24" fill="{T1_FILL}" '
        f'stroke="{T1_STROKE}" stroke-width="1.2"/>'
    )
    emit(
        '<text x="649" y="76" font-size="11" font-weight="700" fill="#111111" '
        'text-anchor="middle">Proxy Inverso y Balanceador L7 (reverse-proxy — Nginx)</text>'
    )

    box(
        432,
        94,
        186,
        40,
        [
            ("Terminación TLS", 9.6, "700", C_DARK),
            ("(HTTPS/WSS :443, HSTS, :80 → 301)", 8.7, "400", C_DARK),
        ],
    )
    box(
        642,
        94,
        224,
        40,
        [
            ("Endurecimiento HTTP y Gzip", 9.5, "700", C_DARK),
            ("(Cabeceras, 6M, JSON / GeoJSON)", 8.6, "400", C_DARK),
        ],
    )
    box(
        472,
        146,
        354,
        42,
        [
            ("Balanceador L7 y Enrutamiento Inverso", 9.6, "700", C_DARK),
            ("(upstream gateway_cluster ×2, least_conn, keepalive 64,", 8.6, "400", C_DARK),
            ("reintento solo 502; rutas /, /account, /api, /api/ws)", 8.6, "400", C_DARK),
        ],
    )
    arrow_line(618, 114, 640, 114)
    arrow_path("M 866,114 L 874,114 L 874,167 L 828,167")

    # Relacion T5 -> T4
    arrow_line(645, 210, 645, 254, C_DARK, 1.3, "4,3", "arrow-md")
    emit('<rect x="551" y="222" width="188" height="17" fill="#ffffff"/>')
    emit(
        '<text x="645" y="234" font-size="11" font-weight="700" fill="#111111" '
        'text-anchor="middle">Permitido usar debajo - 2</text>'
    )

    # Bypass controlado T5 -> T3
    arrow_path(
        "M 896,122 L 1104,122 L 1104,536 L 946,536",
        C_ORANGE,
        1.6,
        "5,3",
        "arrow-orange",
    )
    emit(
        '<rect x="1012" y="294" width="184" height="76" fill="#ffffff" '
        'stroke="#fdba74" stroke-width="1"/>'
    )
    for idx, (txt, fw, fs) in enumerate(
        [
            ("Permitido usar", "700", 9.5),
            ("(Balanceo L7 Directo API:", "400", 8.7),
            ("/api/* y /api/ws → gateway-1/2,", "400", 8.7),
            ("least_conn; sin acceso a T2/T1)", "400", 8.7),
        ]
    ):
        emit(
            f'<text x="1104" y="{311 + idx * 14}" font-size="{fs}" '
            f'font-weight="{fw}" fill="{C_ORANGE}" text-anchor="middle">'
            f"{escape(txt)}</text>"
        )

    # =========================================================================
    # T4: Presentacion
    # =========================================================================
    emit("<!-- ================= T4: Presentación ================= -->")
    emit(
        '<text x="303" y="276" font-size="12" font-weight="700" fill="#111111" '
        'text-anchor="end">T4</text>'
    )
    emit(
        f'<rect x="325" y="256" width="640" height="174" fill="{T2_FILL}" '
        f'fill-opacity="0.35" stroke="{T2_STROKE}" stroke-width="1.3"/>'
    )
    emit(
        '<text x="335" y="273" font-size="12" font-weight="700" fill="#111111">'
        "Presentación</text>"
    )

    # T2-A: geopicto-mobile
    emit(
        f'<rect x="343" y="282" width="292" height="134" fill="#ffffff" '
        f'stroke="{T2_STROKE}" stroke-width="1.2"/>'
    )
    emit(
        f'<rect x="343" y="282" width="292" height="24" fill="{T2_FILL}" '
        f'stroke="{T2_STROKE}" stroke-width="1.2"/>'
    )
    emit(
        '<text x="489" y="298" font-size="10.8" font-weight="700" fill="#111111" '
        'text-anchor="middle">Contexto / Hooks (geopicto-mobile)</text>'
    )
    box(357, 316, 114, 36, [("Pantallas y", 9.8, "400", C_DARK), ("Componentes", 9.8, "400", C_DARK)])
    box(507, 316, 114, 36, [("Contexto y", 9.8, "400", C_DARK), ("Hooks de Estado", 9.8, "400", C_DARK)])
    box(357, 368, 114, 36, [("Estado de", 9.8, "400", C_DARK), ("UI / Mapa", 9.8, "400", C_DARK)])
    box(507, 368, 114, 36, [("Clientes API", 9.8, "400", C_DARK), ("HTTPS / WSS", 9.8, "400", C_DARK)])
    arrow_line(471, 334, 505, 334, dash=None)
    arrow_line(564, 352, 564, 366)
    arrow_line(507, 386, 473, 386)

    # T2-B: geopicto-web
    emit(
        f'<rect x="655" y="282" width="292" height="134" fill="#ffffff" '
        f'stroke="{T2_STROKE}" stroke-width="1.2"/>'
    )
    emit(
        f'<rect x="655" y="282" width="292" height="24" fill="{T2_FILL}" '
        f'stroke="{T2_STROKE}" stroke-width="1.2"/>'
    )
    emit(
        '<text x="801" y="298" font-size="10.8" font-weight="700" fill="#111111" '
        'text-anchor="middle">SSR / App Router (geopicto-web)</text>'
    )
    box(669, 316, 114, 36, [("Componentes", 9.8, "400", C_DARK), ("de Servidor", 9.8, "400", C_DARK)])
    box(819, 316, 114, 36, [("Acciones", 9.8, "400", C_DARK), ("de Servidor", 9.8, "400", C_DARK)])
    box(669, 368, 114, 36, [("Hidratación UI", 9.8, "400", C_DARK), ("en Cliente", 9.8, "400", C_DARK)])
    box(819, 368, 114, 36, [("Cliente BFF y", 9.6, "400", C_DARK), ("Cookies Seguras", 9.6, "400", C_DARK)])
    arrow_line(783, 334, 817, 334, dash=None)
    arrow_line(876, 352, 876, 366)
    arrow_line(726, 352, 726, 366)

    # Relacion T2 -> T3
    arrow_line(645, 430, 645, 474, C_DARK, 1.3, "4,3", "arrow-md")
    emit('<rect x="591" y="442" width="108" height="17" fill="#ffffff"/>')
    emit(
        '<text x="645" y="454" font-size="11" fill="#111111" text-anchor="middle">'
        "Permitido usar</text>"
    )

    # =========================================================================
    # T3: Conexion
    # =========================================================================
    emit("<!-- ================= T3: Conexión ================= -->")
    emit(
        '<text x="330" y="496" font-size="12" font-weight="700" fill="#111111" '
        'text-anchor="end">T3</text>'
    )
    emit(
        f'<rect x="346" y="476" width="598" height="208" fill="{T3_FILL}" '
        f'fill-opacity="0.35" stroke="{T3_STROKE}" stroke-width="1.3"/>'
    )
    emit(
        '<text x="356" y="493" font-size="12" font-weight="700" fill="#111111">'
        "Conexión</text>"
    )

    emit(
        f'<rect x="362" y="502" width="566" height="168" fill="#ffffff" '
        f'stroke="{T3_STROKE}" stroke-width="1.2"/>'
    )
    emit(
        f'<rect x="362" y="502" width="566" height="24" fill="{T3_FILL}" '
        f'stroke="{T3_STROKE}" stroke-width="1.2"/>'
    )
    emit(
        '<text x="645" y="518" font-size="11" font-weight="700" fill="#111111" '
        'text-anchor="middle">Pipeline de Seguridad y Resiliencia (api-gateway ×2 — gateway-1, gateway-2)</text>'
    )

    # Fila 1: Filtros de seguridad (antes de Circuit Breaker)
    box(
        376,
        536,
        162,
        44,
        [
            ("Sanitizador Cabeceras", 9.5, "700", C_DARK),
            ("(Limpia X-User-ID forjadas)", 8.7, "400", C_DARK),
        ],
    )
    box(
        560,
        536,
        170,
        44,
        [
            ("Auth y Lista Negra", 9.5, "700", C_DARK),
            ("(JWT HS256 + Redis DB 1)", 8.7, "400", C_DARK),
        ],
    )
    box(
        752,
        536,
        162,
        44,
        [
            ("Limitador de Tasa", 9.5, "700", C_DARK),
            ("(Token Bucket / 429, interop)", 8.6, "400", C_DARK),
        ],
    )

    # Fila 2: Resiliencia + Descubrimiento / Balanceo
    box(
        388,
        604,
        244,
        54,
        [
            ("Circuit Breaker y Fallback", 9.6, "700", C_DARK),
            ("(Resilience4j — 6 disyuntores por servicio,", 8.5, "400", C_DARK),
            ("TimeLimiter 3s/15s, 503 degraded: true)", 8.5, "400", C_DARK),
        ],
    )
    box(
        662,
        604,
        244,
        54,
        [
            ("Service Discovery y Balanceo", 9.6, "700", C_DARK),
            ("(Consul lb:// / lb:ws://, caché 5s +", 8.5, "400", C_DARK),
            ("LastKnownInstances, RouteLocator, CORS)", 8.5, "400", C_DARK),
        ],
    )

    arrow_line(538, 558, 558, 558)
    arrow_line(730, 558, 750, 558)
    arrow_path("M 833,580 L 833,592 L 510,592 L 510,602")
    arrow_line(632, 631, 660, 631)

    # Relacion T3 -> T2
    arrow_line(645, 684, 645, 728, C_DARK, 1.3, "4,3", "arrow-md")
    emit('<rect x="565" y="696" width="160" height="17" fill="#ffffff"/>')
    emit(
        '<text x="645" y="708" font-size="11" font-weight="700" fill="#111111" '
        'text-anchor="middle">Permitido usar debajo</text>'
    )

    # Bypass controlado T3 -> T1 (Redis DB 1 + Consul lb://)
    arrow_path(
        "M 944,592 L 1278,592 L 1278,1140 L 1110,1140",
        C_RED,
        1.6,
        "5,3",
        "arrow-red",
    )
    emit(
        '<rect x="1190" y="810" width="176" height="90" fill="#ffffff" '
        'stroke="#fca5a5" stroke-width="1"/>'
    )
    for idx, (txt, fw, fs) in enumerate(
        [
            ("Permitido usar", "700", 9.5),
            ("(Redis DB 1: Rate Limit", "400", 8.5),
            ("y Lista Negra JWT fail-open;", "400", 8.5),
            ("Consul :8500: consulta", "400", 8.5),
            ("instancias passing lb://)", "400", 8.5),
        ]
    ):
        emit(
            f'<text x="1278" y="{827 + idx * 14}" font-size="{fs}" '
            f'font-weight="{fw}" fill="{C_RED}" text-anchor="middle">'
            f"{escape(txt)}</text>"
        )

    # =========================================================================
    # T2: Logica
    # =========================================================================
    emit("<!-- ================= T2: Lógica ================= -->")
    emit(
        '<text x="42" y="750" font-size="12" font-weight="700" fill="#111111" '
        'text-anchor="end">T2</text>'
    )
    emit(
        f'<rect x="54" y="730" width="1114" height="260" fill="{T4_FILL}" '
        f'fill-opacity="0.35" stroke="{T4_STROKE}" stroke-width="1.3"/>'
    )
    emit(
        '<text x="66" y="747" font-size="12" font-weight="700" fill="#111111">'
        "Lógica</text>"
    )

    # T4-A: Capas REST
    emit(
        f'<rect x="70" y="756" width="408" height="202" fill="#ffffff" '
        f'stroke="{T4_STROKE}" stroke-width="1.2"/>'
    )
    emit(
        f'<rect x="70" y="756" width="408" height="36" fill="{T4_FILL}" '
        f'stroke="{T4_STROKE}" stroke-width="1.2"/>'
    )
    emit(
        '<text x="274" y="771" font-size="10.8" font-weight="700" fill="#111111" '
        'text-anchor="middle">Capas REST (auth ×2, messages ×2,</text>'
    )
    emit(
        '<text x="274" y="785" font-size="10.8" font-weight="700" fill="#111111" '
        'text-anchor="middle">profile, rating, reputation)</text>'
    )

    box(
        84,
        804,
        178,
        58,
        [
            ("Presentación", 9.5, "700", C_DARK),
            ("(handler, schema, Interop Adapter:", 8.4, "400", C_DARK),
            ("GeoJSON RFC 7946 / CloudEvents", 8.4, "400", C_DARK),
            ("v1.0 / RFC 9457 en messages)", 8.4, "400", C_DARK),
        ],
    )
    box(
        286,
        804,
        178,
        58,
        [
            ("Aplicación", 9.5, "700", C_DARK),
            ("(service, revocación auth,", 8.4, "400", C_DARK),
            ("Cache-Aside Manager + LIMIT e", 8.4, "400", C_DARK),
            ("idempotencia CE en messages)", 8.4, "400", C_DARK),
        ],
    )
    box(
        84,
        882,
        178,
        64,
        [
            ("Infraestructura", 9.5, "700", C_DARK),
            ("(repository, AMQP Quorum, MinIO,", 8.4, "400", C_DARK),
            ("Redis DB 1 auth / DB 2 messages,", 8.4, "400", C_DARK),
            ("entrypoint Consul /health)", 8.4, "400", C_DARK),
        ],
    )
    box(
        286,
        882,
        178,
        64,
        [
            ("Dominio", 9.8, "700", C_DARK),
            ("(entidades de dominio —", 8.7, "400", C_DARK),
            ("sin dependencias salientes)", 8.7, "400", C_MUTED),
        ],
    )
    arrow_line(262, 833, 284, 833)
    arrow_line(375, 862, 375, 880)
    arrow_path("M 332,862 L 332,872 L 173,872 L 173,880")
    arrow_line(262, 914, 284, 914)

    # T4-B: Capas GraphQL
    emit(
        f'<rect x="492" y="756" width="320" height="202" fill="#ffffff" '
        f'stroke="{T4_STROKE}" stroke-width="1.2"/>'
    )
    emit(
        f'<rect x="492" y="756" width="320" height="36" fill="{T4_FILL}" '
        f'stroke="{T4_STROKE}" stroke-width="1.2"/>'
    )
    emit(
        '<text x="652" y="778" font-size="10.8" font-weight="700" fill="#111111" '
        'text-anchor="middle">Capas GraphQL (network ×2)</text>'
    )

    box(
        506,
        804,
        132,
        58,
        [
            ("Presentación", 9.6, "700", C_DARK),
            ("(gql / Strawberry)", 8.9, "400", C_DARK),
        ],
    )
    box(
        666,
        804,
        132,
        58,
        [
            ("Aplicación", 9.6, "700", C_DARK),
            ("(servicios de red)", 8.9, "400", C_DARK),
        ],
    )
    box(
        506,
        882,
        132,
        64,
        [
            ("Infraestructura", 9.5, "700", C_DARK),
            ("(repositorios, AMQP", 8.5, "400", C_DARK),
            ("/ HTTP broker,", 8.5, "400", C_DARK),
            ("entrypoint Consul)", 8.5, "400", C_DARK),
        ],
    )
    box(
        666,
        882,
        132,
        64,
        [
            ("Dominio", 9.8, "700", C_DARK),
            ("(modelos)", 8.9, "400", C_DARK),
        ],
    )
    arrow_line(638, 833, 664, 833)
    arrow_line(732, 862, 732, 880)
    arrow_path("M 696,862 L 696,872 L 572,872 L 572,880")
    arrow_line(638, 914, 664, 914)

    # T4-C: Capas Orientadas a Eventos
    emit(
        f'<rect x="826" y="756" width="328" height="202" fill="#ffffff" '
        f'stroke="{T4_STROKE}" stroke-width="1.2"/>'
    )
    emit(
        f'<rect x="826" y="756" width="328" height="36" fill="{T4_FILL}" '
        f'stroke="{T4_STROKE}" stroke-width="1.2"/>'
    )
    emit(
        '<text x="990" y="771" font-size="10.8" font-weight="700" fill="#111111" '
        'text-anchor="middle">Capas Orientadas a Eventos</text>'
    )
    emit(
        '<text x="990" y="785" font-size="10.8" font-weight="700" fill="#111111" '
        'text-anchor="middle">(moderation, email, realtime)</text>'
    )

    box(
        840,
        804,
        138,
        58,
        [
            ("Punto de Entrada", 9.5, "700", C_DARK),
            ("(consumidores AMQP", 8.6, "400", C_DARK),
            ("Quorum, ws_socket,", 8.6, "400", C_DARK),
            ("router)", 8.6, "400", C_DARK),
        ],
    )
    box(
        1002,
        804,
        138,
        58,
        [
            ("Núcleo", 9.5, "700", C_DARK),
            ("(servicios, reglas YAML,", 8.6, "400", C_DARK),
            ("event_router, dominio)", 8.6, "400", C_DARK),
        ],
    )
    box(
        854,
        882,
        270,
        64,
        [
            ("Soporte y Salida", 9.5, "700", C_DARK),
            ("(plantillas, SMTP, AMQP Quorum, Redis DB 0", 8.6, "400", C_DARK),
            ("y entrypoint Consul /health solo en realtime)", 8.6, "400", C_DARK),
        ],
    )
    arrow_line(978, 833, 1000, 833, dash=None)
    arrow_path("M 1140,833 L 1147,833 L 1147,914 L 1126,914")

    # Nota inferior dentro de T4
    emit(
        '<text x="70" y="976" font-size="8.9" fill="#374151">'
        "Clúster activo-activo: auth ×2, messages ×2, network ×2. Auto-registro en Consul "
        "(/health) vía scripts/consul-register.sh en los 7 servicios enrutados (sin moderation ni email)."
        "</text>"
    )

    # Relacion T4 -> T5
    arrow_line(645, 990, 645, 1040, C_DARK, 1.3, "4,3", "arrow-md")
    emit('<rect x="470" y="1003" width="350" height="22" fill="#ffffff"/>')
    emit(
        '<text x="645" y="1014" font-size="10.8" font-weight="700" fill="#111111" '
        'text-anchor="middle">Permitido usar</text>'
    )
    emit(
        '<text x="645" y="1025" font-size="8.4" fill="#374151" text-anchor="middle">'
        "(BD propia por servicio; Redis DB 2 exclusivo de messages; DB 1 auth; DB 0 realtime)"
        "</text>"
    )

    # =========================================================================
    # T1: Datos, Mensajeria y Registro
    # =========================================================================
    emit("<!-- ================= T1: Datos, Mensajería y Registro ================= -->")
    emit(
        '<text x="166" y="1064" font-size="12" font-weight="700" fill="#111111" '
        'text-anchor="end">T1</text>'
    )
    emit(
        f'<rect x="182" y="1042" width="926" height="196" fill="{T5_FILL}" '
        f'fill-opacity="0.45" stroke="{T5_STROKE}" stroke-width="1.3"/>'
    )
    emit(
        '<text x="194" y="1061" font-size="12" font-weight="700" fill="#111111">'
        "Datos, Mensajería y Registro</text>"
    )

    # 4 tarjetas limpias dentro de T5 (2 filas x 2 columnas)
    # Fila 1 Izquierda: BD Criticas Hot Spare
    box(
        198,
        1070,
        444,
        66,
        [
            ("BD Críticas Hot Spare (WAL Streaming)", 9.6, "700", C_BLUE),
            ("auth-db-primary → auth-db-replica (PostgreSQL 18)", 8.8, "400", C_DARK),
            ("messages-db-primary → messages-db-replica (PostGIS 18-3.6)", 8.8, "400", C_DARK),
        ],
        fill="#ffffff",
        stroke="#82b366",
        stroke_w=1.0,
        rx=3,
    )

    # Fila 1 Derecha: Persistencia y Objetos
    box(
        654,
        1070,
        438,
        66,
        [
            ("Persistencia por Servicio y Objetos", 9.6, "700", C_DARK),
            ("network-db (MongoDB), profile-db, rating-db, reputation-db,", 8.8, "400", C_DARK),
            ("moderation-db, email-db (PostgreSQL), minio (S3), mailpit (SMTP)", 8.8, "400", C_DARK),
        ],
        fill="#ffffff",
        stroke="#82b366",
        stroke_w=1.0,
        rx=3,
    )

    # Fila 2 Izquierda: Mensajeria en Cluster y Registro
    box(
        198,
        1146,
        444,
        66,
        [
            ("Mensajería en Clúster y Registro de Servicios", 9.6, "700", C_CYAN),
            ("broker: Clúster RabbitMQ Quorum (rabbitmq-1/2/3 + rabbitmq-lb HAProxy)", 8.6, "400", C_DARK),
            ("consul (:8500): Service Registry y healthchecks en gateway_net", 8.6, "400", C_DARK),
        ],
        fill="#ffffff",
        stroke="#0e7490",
        stroke_w=1.0,
        rx=3,
    )

    # Fila 2 Derecha: Redis segmentado
    box(
        654,
        1146,
        438,
        66,
        [
            ("redis — Estado Compartido y Caché (Segmentado por DB)", 9.6, "700", "#b91c1c"),
            ("DB 0: WS Pub/Sub y tickets (realtime)  |  DB 1: Rate Limit + Blacklist JWT", 8.5, "400", C_DARK),
            ("DB 2: Cache-Aside geoespacial e idempotencia CloudEvents (messages ×2)", 8.5, "400", C_AMBER),
        ],
        fill="#ffffff",
        stroke="#dc2626",
        stroke_w=1.0,
        rx=3,
    )

    emit(
        '<text x="645" y="1229" font-size="9.0" fill="#374151" text-anchor="middle">'
        "Aislamiento por redes (12 redes Docker, 11 internal: true; 35 contenedores): "
        "ningún servicio accede a bases de datos o recursos T1 no autorizados."
        "</text>"
    )

    emit("</svg>")
    return "\n".join(out) + "\n"


def main() -> None:
    root = Path(__file__).resolve().parents[3]
    target = root / "docs" / "diagrams" / "p4" / "Layered View P4.svg"
    target.parent.mkdir(parents=True, exist_ok=True)
    svg = build_svg()
    target.write_text(svg, encoding="utf-8")
    print(f"Generado: {target} ({len(svg)} bytes)")


if __name__ == "__main__":
    main()
