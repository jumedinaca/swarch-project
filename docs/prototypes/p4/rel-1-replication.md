# Reliability — Escenario 1: Replication Pattern (Hot Spare)

> Borrador para la sección *Reliability* de `p4_2F.md` — Responsable: Persona 3 (P4).

## Problema

En el Prototipo 3, las bases de datos relacionales críticas de GeoPicto —`auth-db` (credenciales Argon2id, usuarios y sesiones/refresh tokens en PostgreSQL 18) y `messages-db` (mensajes geolocalizados `GEOGRAPHY(Point, 4326)` con índice GiST en PostgreSQL 18 + PostGIS 3.6, que en las pruebas de estrés de P3 alcanzó **646,9 % de CPU pico**)— operaban como instancias únicas sin respaldo en caliente. Ante la caída o corrupción de cualquiera de estos dos contenedores, la autenticación o el núcleo geoespacial del sistema quedaban completamente inoperantes y expuestos a tiempos prolongados de restauración desde cero.

## Escenario de calidad

| Parte | Especificación |
| :--- | :--- |
| **Fuente del estímulo** | Falla de infraestructura o terminación abrupta del contenedor primario de base de datos (`messages-db-primary` o `auth-db-primary`). |
| **Estímulo** | El nodo primario deja de aceptar conexiones TCP en `:5432` después de haber confirmado escrituras transaccionales (incluyendo geometrías espaciales PostGIS). |
| **Artefacto** | Pares de persistencia replicados `messages-db-primary` → `messages-db-replica` (PostGIS 18-3.6 en `messages_db_net`) y `auth-db-primary` → `auth-db-replica` (PostgreSQL 18 en `auth_db_net`). |
| **Entorno** | Operación normal con replicación física continua de registros WAL (*Streaming Replication*) activa sobre redes internas aisladas (`internal: true`). |
| **Respuesta** | El nodo secundario (*Hot Spare*) mantiene en tiempo real una copia física idéntica y consultable en solo-lectura (`hot_standby = on`, `pg_is_in_recovery() = true`); ante la caída del primario, la réplica se promueve mediante `pg_ctl promote`, sale del modo de recuperación (`pg_is_in_recovery() = false`) y asume lecturas y escrituras sin pérdida de los datos replicados. |
| **Medida de la respuesta** | Estado `streaming` activo con **`0 bytes` de rezago WAL en reposo**, convergencia de escritura primario → *Hot Spare* en **`< 50 ms`**, promoción a primario mediante `pg_ctl promote` en **`< 1 s`** y **`0 %` de pérdida de datos** para transacciones replicadas antes del fallo. |

### Resultados medidos

Ejecución automatizada de `scripts/test-replication.sh` sobre Docker Compose (`postgres:18-alpine` y `postgis/postgis:18-3.6`):

| Medida | `messages-db` (PostGIS 18-3.6) | `auth-db` (PostgreSQL 18) |
| :--- | ---: | ---: |
| Estado en `pg_stat_replication` (`state` / `sync_state`) | `streaming` / `async` | `streaming` / `async` |
| Slot físico (`pg_replication_slots`: `slot_type` / `active`) | `physical` / `true` | `physical` / `true` |
| Rezago WAL en reposo (`sent_lsn - replay_lsn`) | `0 bytes` | `0 bytes` |
| Latencia de replay WAL Primario → *Hot Spare* | `<= 1 ms` (incl. `ST_DWithin`) | `<= 1 ms` |
| Rechazo de escrituras directas en modo *Hot Standby* | Verificado (`read-only`) | Verificado (`read-only`) |
| Tiempo de promoción de *Hot Spare* (`pg_ctl promote`) | `170 ms` | `240 ms` |
| Conservación de registros previos al fallo tras promoción | `5 / 5` (`0 %` pérdida) | `5 / 5` (`0 %` pérdida) |
| Escrituras aceptadas por el *Hot Spare* promovido | `100 %` (`6 / 6` filas) | `100 %` (`6 / 6` filas) |
| Verificaciones totales de `scripts/test-replication.sh` | **38 / 38 PASS (`0 FAIL`)** | **38 / 38 PASS (`0 FAIL`)** |

Adicionalmente, tras ejecutar la suite funcional de extremo a extremo `node scripts/smoke-test.mjs --insecure` (**`52 / 52 OK`**) a través de `https://localhost` (`reverse-proxy` → `gateway-1/2` → `auth` / `messages`), se comprobó paridad exacta de filas y posición de registro WAL entre primarios y réplicas en caliente (`auth-db`: `5` usuarios, `lsn = 0/700C218` en primario y réplica; `messages-db`: `2` mensajes persistidos, `lsn = 0/A004030` en primario y réplica).

## Tácticas aplicadas

Siguiendo la taxonomía de tácticas de disponibilidad (*Availability*) de *Bass, Clements & Kazman*:

- **Detección de fallos — *Heartbeat / Health Check*:** Docker Compose supervisa cada 5 s tanto la disponibilidad del motor (`pg_isready`) como el rol exacto de las réplicas (`SELECT pg_is_in_recovery()` igual a `t`), mientras el primario monitorea continuamente la conexión del proceso `walreceiver` en `pg_stat_replication`.
- **Recuperación ante fallos — *Redundancia Hot Spare (Active/Passive Hot Standby)*:** cada primario transmite de forma continua sus registros *Write-Ahead Log* (WAL) a una réplica ya levantada con el motor PostgreSQL/PostGIS inicializado en caliente (`hot_standby = on`), eliminando el tiempo de arranque en frío o de restauración de *dumps* lógicos.
- **Recuperación ante fallos — *Spare Promotion (Reconfiguración)*:** al ejecutar `pg_ctl promote`, la réplica elimina `standby.signal`, abre una nueva línea de tiempo (*timeline*) de escritura en milisegundos (`170–240 ms`) y pasa a aceptar transacciones de lectura y escritura.
- **Recuperación ante fallos — *State Resynchronization*:** cuando una réplica arranca con su volumen vacío (o tras una re-sincronización limpia), `scripts/db-replication/replica-entrypoint.sh` ejecuta `pg_basebackup -Fp -Xs -R -S <slot>` para clonar físicamente los bloques de datos y enganchar el flujo WAL desde el *physical replication slot* sin brechas de segmentos.

## Patrón aplicado: Replication Pattern (Hot Spare)

La implementación se estructura en tres artefactos reutilizables bajo `scripts/db-replication/` sin alterar el código de dominio de `auth` ni de `messages`:

1. **Inicialización y reconciliación del primario (`00-init-replication.sh` y `primary-entrypoint.sh`).** Ambos primarios arrancan con `wal_level=replica`, `max_wal_senders=10`, `max_replication_slots=10`, `hot_standby=on`, `wal_keep_size=64MB`, `hot_standby_feedback=on` y `wal_log_hints=on`. En volúmenes nuevos, `00-init-replication.sh` configura `pg_hba.conf`, crea el rol `replicator` y registra el *physical replication slot* (`auth_replica_slot` / `messages_replica_slot`). En volúmenes preexistentes del Prototipo 3, `primary-entrypoint.sh` reconcilia de forma idempotente esos mismos recursos al arrancar sin perder los datos previos.
2. **Clonación física y modo *Hot Standby* en la réplica (`replica-entrypoint.sh`).** Cada réplica utiliza un volumen dedicado (`auth_replica_data`, `messages_replica_data`). En el primer arranque, espera a que su primario esté sano, clona el directorio `$PGDATA` (`/var/lib/postgresql/18/docker`) con `pg_basebackup -Fp -Xs -P -R -S <slot>`, verifica la presencia explícita de `standby.signal` y levanta PostgreSQL en modo `hot_standby=on`.
3. **Transparencia DNS para los microservicios.** `auth-db-primary` conserva el alias de red `auth-db` dentro de `auth_db_net` y `messages-db-primary` conserva el alias `messages-db` dentro de `messages_db_net`. Así, las cadenas `DATABASE_URL` existentes de `auth` y `messages` siguen resolviendo sin cambios.

## Decisiones arquitectónicas

### D1. *Hot Spare* frente a *Warm Spare* y *Cold Spare*

| Alternativa | Por qué no |
| :--- | :--- |
| *Cold Spare* (restaurar *backup* al fallar) | RTO de varios minutos y pérdida de todas las transacciones ocurridas desde el último respaldo periódico. |
| *Warm Spare* (envío de archivos WAL sin motor de consultas activo) | No permite verificar en caliente consultas PostGIS (`ST_DWithin`) sobre la réplica ni absorber lecturas de diagnóstico antes de promover. |
| ***Hot Spare* con *Streaming Replication* (elegida)** | Replay continuo sub-milisegundo (`<= 1 ms`), motor PostGIS listo en caliente y promoción con `pg_ctl promote` en `< 250 ms`. |

**Consecuencia:** dos contenedores adicionales en ejecución continua (~60–90 MiB RAM combinados en reposo) y duplicación del almacenamiento en disco para `auth` y `messages`.

### D2. Replicación en *streaming* asíncrona con *Physical Replication Slots*

| Alternativa | Por qué no |
| :--- | :--- |
| Replicación síncrona estricta (`synchronous_commit = remote_apply`) | Añade un RTT de red y *fsync* doble a cada escritura, y si la única réplica cae o se reinicia, **bloquea las escrituras del primario**, reduciendo la disponibilidad en una topología de 2 nodos. |
| Replicación asíncrona sin *replication slot* | Si la réplica se desconecta temporalmente durante una ráfaga de escrituras, el primario puede reciclar segmentos WAL y romper la replicación. |
| **Streaming asíncrono + *Physical Replication Slot* + `wal_keep_size=64MB` (elegida)** | No bloquea al primario si cae la réplica, garantiza retención de segmentos WAL mientras la réplica se reconecta y mantiene un rezago práctico `<= 1 ms` en la red local de Docker. |

**Riesgo aceptado:** ante un corte instantáneo no ordenado (`SIGKILL` / pérdida eléctrica) exactamente entre el `COMMIT` local y el envío por socket del último registro WAL, podría existir una ventana teórica de pocos milisegundos (`RPO ≈ 0`, no estrictamente cero matemático como en quórum síncrono de 3 nodos).

### D3. Alcance focalizado en `auth-db` y `messages-db`

En lugar de duplicar las 8 bases de datos del sistema (lo que añadiría 8 contenedores de BD en un host de recursos acotados), se replican los dos almacenes críticos del camino síncrono principal: `auth-db` (puerta de acceso de toda sesión autenticada) y `messages-db` (núcleo funcional geoespacial y principal cuello de botella de P3 con 646,9 % de CPU). El resto de almacenes secundarios o asíncronos (`moderation-db`, `email-db`, `rating-db`, `reputation-db`, `profile-db`, `network-db`) mantienen persistencia en volumen dedicado y tolerancia asíncrona vía RabbitMQ / Circuit Breaker.

### D4. Promoción controlada sin *daemon* externo de *autofailover*

En una topología de solo 2 nodos de base de datos (1 primario + 1 réplica) sin un tercer árbitro de consenso dedicado para BD, la promoción automática ante una pausa transitoria de red puede provocar *split-brain* (dos primarios aceptando escrituras divergentes). Por ello se expone la promoción determinista mediante `pg_ctl promote` (validada extremo a extremo en `scripts/test-replication.sh`); en un despliegue productivo multi-nodo se integraría Patroni sobre un clúster Consul/etcd de 3 nodos con *fencing*.

## Seguridad (S1–S5)

- **S2, Reverse Proxy (*Limit Exposure*):** ni `auth-db-primary`, `auth-db-replica`, `messages-db-primary` ni `messages-db-replica` declaran `ports:` hacia el *host* (verificado automáticamente en `test-replication.sh` y `test-reverse-proxy.sh`).
- **S3, Network Segmentation:** `auth-db-primary` y `auth-db-replica` residen exclusivamente en `auth_db_net` (`internal: true`); `messages-db-primary` y `messages-db-replica` residen exclusivamente en `messages_db_net` (`internal: true`). El flujo WAL nunca cruza `gateway_net`, `broker_net`, `redis_net` ni `edge_net`.
- **Mínimo privilegio y autenticación fuerte:** la replicación no utiliza el superusuario `postgres`, sino el rol dedicado `replicator` (`REPLICATION LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE`), autenticado mediante `SCRAM-SHA-256` en `pg_hba.conf` y credenciales protegidas en `.pgpass` (`chmod 0600`).

## Impacto en las vistas

- **C&C:** los almacenes `auth-db` y `messages-db` pasan a representarse como pares Primario + *Hot Spare* (`auth-db-primary` → `auth-db-replica` y `messages-db-primary` → `messages-db-replica`) unidos por un conector continuo de *WAL Streaming Replication* (`:5432`).
- **Despliegue:** se incorporan los contenedores `auth-db-replica` (`postgres:18-alpine`, volumen `auth_replica_data`) en `auth_db_net` y `messages-db-replica` (`postgis/postgis:18-3.6`, volumen `messages_replica_data`) en `messages_db_net`, ambos con `internal: true` y sin puertos publicados al *host*.
- **Capas:** en el *Tier 5 (Data & Messaging)* se incorporan las *PostgreSQL Hot Spare Replicas* sincronizadas horizontalmente por replicación física WAL dentro del mismo nivel de persistencia, preservando las reglas estrictas *Allowed to use* desde *Tier 4*.

## Verificación

```bash
docker compose up --build -d --wait
./scripts/test-replication.sh
```
