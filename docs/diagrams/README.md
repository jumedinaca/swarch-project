# Diagramas Arquitectónicos — GeoPicto

Este directorio organiza las vistas arquitectónicas del proyecto en dos secciones, manteniendo los archivos originales en la raíz (`C&C view.svg`, `Deployment Structure.svg`, `Layered Structured.jpeg`, `descomposition.jpeg`) para no romper los enlaces del documento [p2_2F.md](../prototypes/p2/p2_2F.md).

---

## 1. Diagramas del Prototipo 2 corregidos ([`p2-corregidos/`](./p2-corregidos/))

Correcciones a las tres estructuras observadas en la entrega del Prototipo 2 (manteniendo la vista C&C original aprobada en [`C&C view.svg`](./C%26C%20view.svg)):

| Vista | Archivo | Corrección aplicada |
| :--- | :--- | :--- |
| **Capas** | [`p2-corregidos/Layered View.svg`](./p2-corregidos/Layered%20View.svg) | Tiers `T1–T4` con flechas `Allowed to use` hacia abajo, subarquitecturas internas por componente/patrón (`Context/Hooks`, `SSR`, `Layered REST`, `Layered GraphQL`, `Layered event_driven`) y caja limpia `Data`. |
| **Despliegue** | [`p2-corregidos/Deployment View.svg`](./p2-corregidos/Deployment%20View.svg) | Elementos de software externos conectados con flechas `Deployed_in` a cada `Execution Environment` dentro de los 24 contenedores en el nodo Host, diferenciando puertos expuestos (`8081`, `8082`, `8080`, `8025`) de internos y volúmenes nombrados. |
| **Descomposición** | [`p2-corregidos/Decomposition View.svg`](./p2-corregidos/Decomposition%20View.svg) | Árbol funcional (`Root` → `Modules` → `SubModules` → `Functionalities` con relación `Is part of`) sin mezclar infraestructura técnica ni motores de bases de datos. |

---

## 2. Diagramas nuevos del Prototipo 3 ([`p3/`](./p3/))

Vistas actualizadas para la Entrega 3 incorporando los **5 escenarios de seguridad** (*Secure Channel TLS*, *Reverse Proxy Nginx*, *Network Segmentation*, *Rate Limiting* y *Distributed Token Revocation Blacklist* en Redis):

| Vista | Archivo | Novedades de Entrega 3 |
| :--- | :--- | :--- |
| **Componentes y Conectores (C&C)** | [`p3/C&C View P3.svg`](./p3/C%26C%20View%20P3.svg) | Añade `reverse-proxy` (HTTPS/WSS `:443`) al frente de frontends y `api-gateway`, diferencia conectores `HTTPS` externos (TLS) de `HTTP` internos combinados (`reverse-proxy → api-gateway`, `geopicto-web → api-gateway`), separa el cilindro `minio` de `profile-db`, y muestra los conectores RESP hacia `redis` (Rate Limit y Token Blacklist por `sid`). |
| **Capas** | [`p3/Layered View P3.svg`](./p3/Layered%20View%20P3.svg) | **5 Tiers (`T1–T5`):** `T1` (`Edge / Reverse Proxy`) con relación **`Allowed to use below - 2`** hacia `T2` y `T3` (`/api/*`, `/api/ws`, sin acceso a `T4` ni `T5`), `T2` (`Presentation`), `T3` (`Connection` — pipeline `Header Sanitizer → Auth & Blacklist → Rate Limiter → Routing`, relación `Allowed to use below` hacia `T4` y conexión roja hacia `redis` en `T5`), `T4` (`Logic` con `Domain` sin dependencias salientes hacia `Infrastructure`) y `T5` (`Data & Messaging`). |
| **Despliegue** | [`p3/Deployment View P3.svg`](./p3/Deployment%20View%20P3.svg) | Nodo externo `<<device>> Client Device` cruzando red no confiable (`HTTPS/WSS :443` y `HTTP :80 → 301`) hacia **25 contenedores** (`reverse-proxy` como único servicio con puertos expuestos `:80` y `:443`) y topología de **12 redes segmentadas (`11 internal: true`)**: `edge_net` (Perimeter Bridge Network), `gateway_net`, `broker_net` (solo RabbitMQ + 9 servicios), `redis_net` (solo Redis + `gateway`, `auth`, `socket-gateway`) y 8 redes aisladas de datos (`*_db_net` / `*_data_net`). |
| **Descomposición** | [`p3/Decomposition View P3.svg`](./p3/Decomposition%20View%20P3.svg) | Descomposición estrictamente **funcional** en inglés con los 6 módulos de servicios de C&C orientados al usuario: `Auth`, `Messages`, `Network`, `Profile`, `Rating` y `Reputation`. |

---

## 3. Diagramas del Prototipo 4 ([`p4/`](./p4/))

Vistas actualizadas para la Entrega 4 (*Performance & Scalability*, *Reliability* e *Interoperability*), preservando los 5 escenarios de seguridad de P3.

| Vista | Archivo | Fuente editable | Novedades de Entrega 4 |
| :--- | :--- | :--- | :--- |
| **Despliegue** | [`p4/Deployment View P4.svg`](./p4/Deployment%20View%20P4.svg) | [`editables/deployment_view_p4.py`](./editables/deployment_view_p4.py) | **35 contenedores**: pool `gateway-1/2` balanceado por `reverse-proxy` (L7, `least_conn`), `consul` en `gateway_net`, clúster activo-activo de `auth`, `messages` y `network`, clúster `rabbitmq-1/2/3` + `rabbitmq-lb`, réplicas *Hot Spare* de `auth-db` y `messages-db` con replicación WAL, y `messages` conectado a `redis_net` (Cache-Aside). Se conservan las mismas 12 redes segmentadas. |

> **⚠️ La Vista de Despliegue P4 se edita en el script, no en el SVG.** El SVG es un archivo generado: cualquier cambio hecho a mano se pierde la próxima vez que se regenere. Para cambiarla, edita las tablas `EDGE`, `SERVICE_ROWS` y `BROKER_NODES` de [`editables/deployment_view_p4.py`](./editables/deployment_view_p4.py) y ejecuta desde la raíz del repo:
>
> ```bash
> python3 docs/diagrams/editables/deployment_view_p4.py
> ```
>
> Solo requiere Python 3 (sin dependencias). Sube siempre juntos el script y el SVG regenerado.
