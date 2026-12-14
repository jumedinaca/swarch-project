# Reliability — Escenario 3: Cluster Pattern (Activo-Activo + Quorum Queues)

> Borrador para la sección *Reliability* de `p4_2F.md` — Responsable: Persona 5 (P4).

## Problema

En el Prototipo 3, los servicios de cómputo críticos (`gateway`, `auth`, `messages`, `network`) y el broker `rabbitmq` se ejecutaban como **nodos únicos**. Una terminación abrupta o un fallo de infraestructura sobre cualquiera de ellos interrumpía el camino síncrono de la aplicación o detenía por completo la mensajería asíncrona: los eventos de moderación, calificación, reputación, perfil y correo quedaban sin publicar o sin consumir hasta restaurar manualmente el contenedor. El broker era, además, el **punto único de fallo (SPOF)** de todos los flujos *fire-and-forget* que desacoplan a los microservicios.

## Escenario de calidad

| Parte | Especificación |
| :--- | :--- |
| **Fuente del estímulo** | Fallo de infraestructura o terminación abrupta de un nodo de cómputo y de un nodo del broker, de forma simultánea (`rabbitmq-2` + `messages-2`). |
| **Estímulo** | `rabbitmq-2` se mata con `SIGKILL` (`docker kill`) y `messages-2` se apaga de forma ordenada (`docker stop`) mientras el sistema recibe tráfico continuo de consulta (`GET /api/messages/nearby`) y de autenticación (`GET /api/auth/profile`). |
| **Artefacto** | Clúster Activo-Activo de aplicación (`gateway-1/2`, `auth-1/2`, `messages-1/2`, `network-1/2`), clúster RabbitMQ de 3 nodos (`rabbitmq-1/2/3`) con **Quorum Queues** y balanceador TCP interno `rabbitmq-lb` (HAProxy) publicado como `rabbitmq:5672` en `broker_net`. |
| **Entorno** | Docker Compose con 35 contenedores y 12 redes segmentadas (`internal: true`); estado compartido mediante Consul (registro y salud) y Redis (Rate Limiting, blacklist JWT y Cache-Aside DB 2). |
| **Respuesta** | • **Aplicación:** el Gateway retira `messages-2` de su pool por Consul y sigue atendiendo con `messages-1`; `auth-1/2` continúa repartiendo el tráfico. <br>• **Broker:** HAProxy marca `rabbitmq-2` como `DOWN` y reconecta las conexiones AMQP nuevas a `rabbitmq-1/3`; las colas *quorum* reeligen líder Raft en la mayoría restante (2/3) sin perder eventos. <br>• **Recuperación:** ambos contenedores vuelven a arrancar, `rabbitmq-2` se reincorpora al clúster y `messages-2` se re-registra en Consul y recibe tráfico de nuevo. |
| **Medida de la respuesta** | **0 %** de peticiones fallidas durante la caída de un nodo de cómputo y uno del broker; **2/3** nodos activos con **0 particiones de red** y **0 líderes de cola** en el nodo caído; **100 %** de continuidad de publicación/moderación y consultas; recuperación completa a **3/3** nodos y **2/2** réplicas sanas. |

### Resultados medidos

Ejecución de `scripts/test-cluster.sh` sobre el stack completo (`docker compose up --build --wait`, **35/35 contenedores healthy**, RabbitMQ 4.4.0 / Erlang 29.1.2, HAProxy 3.2):

| Medida | Resultado |
| :--- | ---: |
| Nodos activos del clúster RabbitMQ | **3/3** (`rabbit@rabbitmq-1/2/3`) |
| Particiones de red reportadas por `rabbitmqctl cluster_status` | **0** (`"partitions": {}`) |
| Colas declaradas y replicadas como *quorum* | **19/19** (`default_queue_type = quorum`) |
| Nodos del broker con puertos al host | **0** (solo `broker_net`) |
| Tiempo de detección de `rabbitmq-2` caído por HAProxy (`tcp-check`) | **8 s** |
| Peticiones a `GET /api/auth/profile` durante la caída | **0 / 468 fallidas** |
| Peticiones a `GET /api/messages/nearby` durante la caída | **0 / 471 fallidas** |
| Nodos activos del broker tras la caída simultánea | **2/3** (`rabbitmq-1`, `rabbitmq-3`) |
| Particiones de red tras la caída (quórum Raft 2/3) | **0** |
| Colas *quorum* con líder en el nodo caído | **0** (re-elección Raft completada) |
| Réplicas `messages` *passing* en Consul tras la caída | **1/2** (la restante sigue atendiendo) |
| Consumidores de larga duración reconectados al nodo vivo | **4/4** (`profile`, `rating`, `reputation`, `socket-gateway` *passing* en Consul) |
| `POST /api/messages` con el broker degradado | **HTTP 201** |
| Publicación + moderación + visibilidad en `/nearby` | **Verificada** (mensaje visible dentro de la ventana de 25 s) |
| Recuperación: nodos del broker / réplicas `messages` | **3/3 nodos**, **2/2 réplicas healthy** |
| Peticiones tras la recuperación | **40/40 atendidas sin errores** |
| Verificaciones totales de `scripts/test-cluster.sh` | **55 / 55 OK (`0 FALLA`)** |

Paralelamente, la re-verificación de segmentación de red del Prototipo 4 (`scripts/test-network-segmentation.sh`, ver Seguridad S3) terminó con **136 / 136 pruebas PASS, 0 FAIL, 0 SKIP**.

## Tácticas aplicadas

Siguiendo la taxonomía de tácticas de disponibilidad (*Availability*) de *Bass, Clements & Kazman*:

- **Detección de fallos — *Heartbeat / Health Check*:** cada nodo RabbitMQ expone `rabbitmq-diagnostics -q ping` cada 10 s; HAProxy aplica `option tcp-check` con `inter 2s fall 2 rise 2`; las 8 réplicas de aplicación tienen healthcheck HTTP en Compose y los 7 servicios enrutados se auto-registran con su propio healthcheck en Consul; el Gateway refresca el catálogo de instancias y descarta las que dejan de estar `passing`.
- **Recuperación ante fallos — *Redundancia Activa-Activa*:** `gateway-1/2`, `auth-1/2`, `messages-1/2` y `network-1/2` atienden simultáneamente detrás del *upstream* de Nginx y del `lb://` de Spring Cloud LoadBalancer. Ningún nodo es *standby*: la capacidad y la disponibilidad no se degradan a la mitad tras un fallo.
- **Recuperación ante fallos — *Quorum Queues (Raft)*:** las 19 colas durables se declaran como *quorum* y se replican en los 3 nodos. La pérdida de `rabbitmq-2` deja una mayoría de 2/3, por lo que Raft reelige líderes y conserva los mensajes confirmados; no existe un instante de cola sin dueño.
- **Recuperación ante fallos — *Connection Failover*:** el balanceador TCP `rabbitmq-lb` mantiene el alias `rabbitmq:5672`; los clientes AMQP (`amqp091-go`, `aio-pika` y el consumidor Elixir) reconectan al alias sin conocer qué nodo murió. En los servicios Go, `messages`, `rating` y `reputation` supervisan su conexión y re-ejecutan el *setup* de colas/consumidores tras una caída; los servicios Python usan `aio_pika.RobustConnection` y el consumidor Elixir queda bajo la supervisión de OTP.
- **Reintroducción — *State Resynchronization / Rejoin*:** `rabbitmq-2` vuelve a arrancar con su volumen y se reincorpora automáticamente mediante `classic_config`; `messages-2` ejecuta sus migraciones idempotentes, se registra de nuevo en Consul y el Gateway lo reincorpora al pool cuando vuelve a `passing`.

## Patrón aplicado: Cluster Pattern

### 1. Clúster Activo-Activo de aplicación (`docker-compose.yml`)

- `auth-1`, `messages-1` y `network-1` son las definiciones base con *anchors* YAML (`&auth-service`, `&messages-service`, `&network-service`); `auth-2`, `messages-2` y `network-2` heredan exactamente la misma configuración con `<<: *…-service`. `gateway-1/2` ya existían desde el Escenario Rel 2 / P&S 1 (Nginx `upstream` + `lb://`).
- Los servicios son **stateless**: el estado compartido vive en Consul (registro y salud), Redis (Rate Limiting DB 1, blacklist JWT DB 1 y Cache-Aside DB 2) y las bases de datos propias de cada servicio (PostgreSQL/PostGIS y MongoDB), por lo que cualquier réplica puede atender cualquier petición.
- Cada réplica conserva el nombre de servicio en Consul (`SERVICE_ID = <servicio>-<hostname>`, p. ej. `auth-e1839105961c`), de modo que el Gateway descubre las dos instancias y balancea entre ellas.
- En redes se añadieron los alias `auth`, `messages` y `network` en `gateway_net` para compatibilidad con configuraciones que aún resuelven por nombre base; la resolución recomendada sigue siendo `lb://` sobre Consul.
- `messages` se conecta a `redis_net` (Cache-Aside de Persona 2) y mantiene `broker_net`; `network` mantiene `network_db_net` y `broker_net`.
- Para serializar las migraciones, `auth-2` y `messages-2` declaran `depends_on` de su réplica `-1` en estado `healthy`. Así, `auth-2` no ejecuta `alembic upgrade head` en paralelo con `auth-1`, y `messages-2` arranca cuando `messages-1` ya aplicó `golang-migrate` (que además usa bloqueo de PostgreSQL). `network-2` no ejecuta migraciones SQL y arranca en paralelo.

### 2. Clúster RabbitMQ de 3 nodos (`broker_net`)

- `rabbitmq-1`, `rabbitmq-2` y `rabbitmq-3` usan `rabbitmq:4-management-alpine`, un `hostname` estable y `RABBITMQ_NODENAME` explícito (`rabbit@rabbitmq-1/2/3`). Los tres comparten el mismo `RABBITMQ_ERLANG_COOKIE` (definido en `x-rabbitmq-cluster-env`, sobreescribible vía `.env`) y un volumen dedicado (`rabbitmq_1_data`, `rabbitmq_2_data`, `rabbitmq_3_data`).
- `scripts/rabbitmq-cluster/rabbitmq.conf` se monta como `/etc/rabbitmq/rabbitmq.conf` en los tres nodos y fija:
  - `default_queue_type = quorum`, de modo que las colas durables que ya declaran los 9 servicios pasan a ser colas Raft replicadas sin tocar el código de los clientes (todas las colas existentes son `durable=true`, no exclusivas y no auto-delete).
  - `cluster_formation.peer_discovery_backend = classic_config` con los tres nombres de nodo, por lo que el orden de arranque no es crítico: cada nodo reintenta unirse a sus pares.
  - `cluster_formation.node_cleanup.only_log_warning = true` para no borrar el estado local de un nodo que arranca antes que el resto.
- Los nodos no publican puertos al host y solo pertenecen a `broker_net`.

### 3. Balanceador TCP interno (`rabbitmq-lb`)

- `scripts/rabbitmq-cluster/haproxy.cfg` define HAProxy 3.2 en `mode tcp`, `balance roundrobin`, `option tcp-check` y `timeout client/server 1h` (conexiones AMQP de larga duración con heartbeats).
- Se publica en `broker_net` con el alias **`rabbitmq`**, por lo que los 9 servicios siguen usando `amqp://geopicto:geopicto@rabbitmq:5672/geopicto` sin reescribir sus clientes. Los 9 `depends_on: rabbitmq` originales pasaron a `rabbitmq-lb` (13 contenedores al contar las réplicas de aplicación).
- El panel de estadísticas se enlaza solo a `127.0.0.1:8404` para el healthcheck del contenedor; no se expone en `broker_net` ni al host.

### 4. Verificación automatizada (`scripts/test-cluster.sh`)

Cinco fases: (1) estado del clúster RabbitMQ, colas *quorum*, alias y aislamiento; (2) salud y registro Consul de las 8 réplicas, con reparto de tráfico entre `auth-1` y `auth-2`; (3) caída simultánea de `rabbitmq-2` (abrupta) y `messages-2` (ordenada) con tráfico continuo, midiendo errores HTTP, nodos Raft, failover de HAProxy y reconexión de los consumidores de larga duración; (4) continuidad de publicación + moderación + consulta con el broker degradado; (5) recuperación completa del broker y de la réplica de aplicación. El script restaura ambos contenedores en su bloque `trap EXIT` incluso si la prueba falla.

La prueba de consumidores detectó y permitió corregir un caso real: `reputation` no recreaba su canal tras la caída del nodo al que estaba conectado, por lo que su `/health` quedaba en 503 y Consul lo retiraba del catálogo. `services/reputation/cmd/api/main.go` ahora vigila la conexión cada 5 s y vuelve a ejecutar el *setup* del consumidor, con el mismo patrón que ya usaban `messages` y `rating`.

## Decisiones arquitectónicas

### D1. *Quorum Queues* frente a colas clásicas espejadas o una sola cola no replicada

| Alternativa | Por qué no |
| :--- | :--- |
| Cola clásica única en un nodo | Si ese nodo cae, la cola y sus mensajes no confirmados quedan inaccesibles: el broker sigue siendo un SPOF lógico. |
| Colas clásicas espejadas (*classic mirroring*) | El espejado clásico está retirado en RabbitMQ 4.x; además requiere sincronización completa y tiene ventanas de inconsistencia tras la promoción. |
| ***Quorum Queues* con Raft (elegida)** | Replicación por mayoría (2/3), re-elección automática de líder, sin pérdida de mensajes confirmados y compatibilidad con las colas durables ya declaradas. |

**Consecuencia:** mayor uso de disco y de red por la replicación (3 copias de cada mensaje) y la necesidad de una mayoría estricta (2/3) para aceptar escrituras; con 3 nodos se tolera exactamente 1 fallo, que es el objetivo del escenario.

### D2. Balanceador TCP interno con alias estable frente a listas de nodos en cada cliente

| Alternativa | Por qué no |
| :--- | :--- |
| Reescribir los 9 clientes con una lista de nodos | Acopla cada servicio (Go, Python y Elixir) a la topología del broker, multiplica los cambios y exige lógica de reintento distinta por lenguaje. |
| Publicar los 3 nodos con DNS *round-robin* | El DNS no retira nodos caídos ni reincorpora los recuperados, y los clientes quedarían enviando conexiones a un nodo muerto. |
| **HAProxy TCP con alias `rabbitmq` (elegida)** | Un único punto de resolución estable, chequeos activos cada 2 s, failover transparente y cero cambios en los clientes AMQP existentes. |

**Riesgo aceptado:** `rabbitmq-lb` es un componente único en el camino de conexión. Mitigación: al ser un proxy sin estado, un reinicio de HAProxy solo obliga a los clientes a reconectar (sus propias políticas de reconexión lo absorben), y el plano de datos del broker sigue replicado en 3 nodos.

### D3. Réplicas como servicios Compose independientes frente a `--scale`

| Alternativa | Por qué no |
| :--- | :--- |
| `docker compose up --scale auth=2` | Los contenedores no tienen nombre predecible, los tests no pueden ejecutar `docker compose exec auth-1`, el registro en Consul depende del `hostname` y `depends_on` no permite serializar migraciones. |
| **Servicios `*-1` / `*-2` con *anchors* YAML (elegida)** | Nombres deterministas para operación y pruebas, configuración idéntica por herencia, `depends_on` explícito para el orden de migraciones y registro Consul por hostname único. |

**Consecuencia:** la definición de cada servicio aparece dos veces en el archivo, pero la configuración se mantiene en un solo lugar gracias a los *anchors*.

### D4. Gestión del broker sin exponerla al host

No se publica `15672` (management) ni `15692` (Prometheus) de ningún nodo, ni el panel de HAProxy. La observabilidad se obtiene con `rabbitmqctl` desde los propios contenedores y con `docker compose logs`; el *management plugin* queda disponible solo dentro de la red interna para diagnóstico. Esto preserva **S2** (mínima exposición) y **S3** (segmentación).

## Seguridad (S2/S3)

- **S3, Network Segmentation — re-verificación P4:** `scripts/test-network-segmentation.sh` se actualizó a la topología de clúster y terminó con **136/136 PASS**. Cubre:
  - **Rutas positivas:** borde → `gateway-1/2`; Gateway → `auth-1/2`, `messages-1/2`, `network-1/2`, `profile`, `rating`, `reputation`, `socket-gateway` y `consul:8500`; cada servicio → `rabbitmq:5672` (alias del balanceador); `rabbitmq-lb` → los 3 nodos; clientes autorizados → `redis:6379` (incluidas las 2 réplicas de `messages` para Cache-Aside); cada servicio → su propia BD; `email` → `mailpit:1025`.
  - **Rutas negativas:** `reverse-proxy`, `frontend` y `profile-web` no alcanzan microservicios internos, bases de datos, Redis, RabbitMQ ni Consul; el Gateway no alcanza bases de datos, `moderation`, `email` ni el broker; los 7 servicios no autorizados no alcanzan Redis; ninguna base de datos cruza a la de otro servicio; `consul`, `redis` y los nodos del broker no se alcanzan entre sí.
  - **Estructura:** `consul` solo en `gateway_net`; `rabbitmq-1/2/3` y `rabbitmq-lb` solo en `broker_net`; `auth-db-replica` solo en `auth_db_net`; `messages-db-replica` solo en `messages_db_net`; ninguno de ellos publica puertos al host.
- **S2, *Limit Exposure*:** los 3 nodos RabbitMQ, `rabbitmq-lb`, `consul`, `auth-db-replica` y `messages-db-replica` no declaran `ports:`; solo `reverse-proxy` publica `:80`/`:443` al host.
- **Mínimo privilegio:** las réplicas de aplicación no reciben credenciales nuevas; reutilizan los secretos y roles ya existentes de su servicio. El cookie Erlang se inyecta por variable de entorno y **no** se versiona en el repositorio (`.env.example` documenta `RABBITMQ_ERLANG_COOKIE` como valor a personalizar).

## Impacto en las vistas

- **C&C:** `gateway-1/2`, `auth-1/2`, `messages-1/2` y `network-1/2` se representan como grupos activo-activo con conectores hacia `consul` (registro/healthcheck) y `lb://` desde el Gateway. El broker pasa de un nodo a un grupo `rabbitmq-1/2/3` con *Quorum Queues* y un conector hacia `rabbitmq-lb`, que a su vez recibe las 9 conexiones AMQP.
- **Despliegue:** se añaden 6 contenedores de aplicación (3 réplicas nuevas), 2 nodos RabbitMQ adicionales, `rabbitmq-lb`, y 3 volúmenes (`rabbitmq_1_data`, `rabbitmq_2_data`, `rabbitmq_3_data`). Todos los nodos del broker y el balanceador quedan en `broker_net` (`internal: true`), sin puertos al host.
- **Capas:** en *T5 (Data & Messaging)* el broker se describe como **RabbitMQ Quorum Cluster** en lugar de una instancia única; en *T4 (Logic)* `auth`, `messages` y `network` son pools horizontales homogéneos, y en *T3 (Connection)* el Gateway mantiene el *load balancing* sobre Consul con tolerancia a la caída de una réplica.

## Verificación

```bash
docker compose up --build -d --wait
./scripts/test-cluster.sh
./scripts/test-network-segmentation.sh
```

`test-cluster.sh` termina con `55 OK, 0 FALLA` y código de salida `0`; `test-network-segmentation.sh` termina con `136 pruebas / 136 pasaron / 0 fallaron` y código de salida `0`. El script de clúster restaura `rabbitmq-2` y `messages-2` al finalizar, incluso si una verificación falla.
