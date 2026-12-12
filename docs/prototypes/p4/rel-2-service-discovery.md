# Reliability — Escenario 2: Service Discovery Pattern

> Borrador para la sección *Reliability* de `p4_2F.md`.

## Problema

En el Prototipo 3 el `api-gateway` enrutaba a direcciones fijas (`http://auth:8080`, `http://messages:8080`, …). Esto tenía dos consecuencias: una réplica nueva no recibía tráfico hasta cambiar la configuración, y el gateway no verificaba la salud de una instancia antes de enviarle peticiones.

## Escenario de calidad

| Parte | Especificación |
| :--- | :--- |
| **Fuente del estímulo** | Una instancia de un microservicio enrutado por el gateway (en la prueba, una réplica de `auth`). |
| **Estímulo** | El proceso termina de forma abrupta y deja de responder `GET /health`. |
| **Artefacto** | Registro de servicios (`consul`) y `api-gateway` (`gateway-1`, `gateway-2`). |
| **Entorno** | Operación normal, con 4 clientes enviando peticiones de forma continua y otra instancia sana del mismo servicio. |
| **Respuesta** | Consul marca la instancia como `critical` y los gateways dejan de enrutarle tráfico, sin intervención manual. Cuando la instancia se recupera, vuelve a recibir tráfico por sí sola. |
| **Medida de la respuesta** | Se deja de enrutar a la instancia caída en **menos de 13 s**; después de esa ventana, **0 peticiones fallidas**. En un apagado ordenado, **0 peticiones fallidas** en todo momento. |

El límite de 13 s es el peor caso teórico: intervalo del healthcheck (5 s) + su timeout (3 s) + caché de instancias del gateway (5 s).

### Resultados medidos

Cuatro ejecuciones de `scripts/test-service-discovery.sh` sobre Docker Compose en un equipo local:

| Medida | Ejec. 1 | Ejec. 2 | Ejec. 3 | Ejec. 4 |
| :--- | ---: | ---: | ---: | ---: |
| Caída abrupta: Consul marca `critical` | 0,7 s | 2,9 s | 1,7 s | 2,8 s |
| Caída abrupta: última petición enviada a la instancia caída | 0,1 s | 6,3 s | 2,4 s | 2,5 s |
| Peticiones fallidas **durante** la ventana de detección | 6 / 261 | 12 / 248 | 9 / 283 | 11 / 281 |
| Peticiones fallidas **después** de la ventana | 0 / 40 | 0 / 40 | 0 / 40 | 0 / 40 |
| Recuperación: desde el arranque hasta `passing` | 9,0 s | 11,6 s | 10,7 s | 11,4 s |
| Apagado ordenado: peticiones fallidas | 0 / 697 | 0 / 658 | 0 / 277 | 0 / 282 |
| Consul detenido: peticiones fallidas | 0 / 40 | 0 / 40 | 0 / 40 | 0 / 40 |
| Consul reiniciado: los 7 servicios registrados de nuevo | 17,9 s | 20,6 s | 15,7 s | 21,2 s |

Service Discovery acota el efecto de una caída abrupta, pero no lo elimina: mientras se detecta la falla, parte de las peticiones llega a la instancia caída y recibe un error en unos 2 s (38 de 1 073 en total, 3,5 %).

## Tácticas aplicadas

- **Detección de fallos — *Monitor* / *Health check*:** Consul consulta `GET /health` de cada instancia cada 5 s. El endpoint también comprueba dependencias del servicio, como su base de datos, así que detecta instancias vivas pero inservibles.
- **Recuperación — *Reconfiguration*:** el conjunto de destinos del gateway se recalcula con las instancias sanas, sin reiniciar ni editar configuración.
- **Recuperación — *Removal from service* y reintroducción:** una instancia que se apaga se retira del registro antes de detenerse; una que se recupera se reincorpora sola.
- **Degradación controlada:** si el registro no responde, el gateway sigue con las últimas instancias conocidas.

## Patrón aplicado: Service Discovery

Se usa la variante de **descubrimiento del lado del cliente** con **auto-registro**:

1. **Registro.** Los 7 servicios enrutados (`auth`, `messages`, `network`, `profile`, `rating`, `reputation`, `socket-gateway`) arrancan mediante un script común, `scripts/consul-register.sh`, que registra la instancia en Consul por su API HTTP. La instancia queda en `critical` hasta que `/health` responde, por lo que no recibe tráfico antes de estar lista.
2. **Resolución.** Las 13 rutas del gateway usan `lb://<servicio>` (`lb:ws://socket-gateway` para el WebSocket). Spring Cloud LoadBalancer pide a Consul solo las instancias `passing` y elige una por petición (ver el escenario *Load Balancer*).
3. **Baja.** Con `SIGTERM`, el script desregistra la instancia, espera 7 s a que los gateways renueven su lista (caché de 5 s) y luego detiene el servicio.
4. **Reconciliación.** Cada 5 s el script comprueba que su instancia siga registrada y, si no, la registra de nuevo. Así el catálogo se reconstruye tras un reinicio de Consul.

Cada instancia se identifica con el *hostname* de su contenedor, que es único y resoluble en la red interna. Por eso una réplica nueva aparece en el catálogo sin configuración adicional.

## Decisiones arquitectónicas

### D1. Consul como registro

| Alternativa | Por qué no |
| :--- | :--- |
| Eureka | Su cliente principal es Java; los servicios son Go, Python y Elixir. |
| DNS de Docker con round-robin | No verifica `/health`: devuelve también instancias vivas pero inservibles. |
| **Consul (elegida)** | API HTTP utilizable desde cualquier lenguaje, healthchecks activos e integración con Spring Cloud. |

**Consecuencia:** un contenedor más y una dependencia nueva para el enrutamiento (ver D4).

### D2. Auto-registro con un script común

| Alternativa | Por qué no |
| :--- | :--- |
| Servicios definidos en archivos de Consul | Estático: una réplica nueva no aparece sola. |
| Un sidecar registrador por servicio | Al menos 7 contenedores adicionales en un entorno con memoria limitada. |
| Registrador que lee el socket de Docker | Montar `docker.sock` da control del host a un contenedor y contradice la segmentación del escenario de seguridad S3. |
| Código de registro en cada servicio | Tres implementaciones distintas dentro de la lógica de dominio. |
| **Script común como `entrypoint` (elegida)** | Una sola implementación para los tres lenguajes, sin tocar el dominio. |

**Consecuencias:** se añade `curl` a las 7 imágenes, y `docker-compose.yml` repite el comando de arranque de cada Dockerfile, porque Compose lo descarta al definir un `entrypoint`. Si cambia uno, hay que cambiar el otro.

### D3. El gateway descubre, pero no se registra

Al gateway llega Nginx mediante su propio `upstream`, y ningún servicio lo busca en Consul. Registrarlo no aportaría nada.

### D4. Un solo nodo de Consul, con tolerancia a su caída

Un único nodo es un **punto único de fallo del descubrimiento**. Se acepta en este prototipo y se mitiga así:

- El gateway conserva las **últimas instancias conocidas** (`LastKnownInstancesSupplier`). La caché de 5 s no bastaba: al vencer, una consulta fallida equivale a una lista vacía y las rutas fallan aunque los servicios estén sanos.
- La consulta a Consul tiene un límite de 1 s, para no retener peticiones.
- La salud del gateway no depende de Consul. De lo contrario, su caída marcaría como no sanos a los dos gateways.

**Limitación que permanece:** mientras Consul está caído no se detectan réplicas nuevas ni instancias que fallen, y un gateway que arranque en ese momento no conoce ningún destino. En producción se usarían 3 nodos con quórum.

### D5. Catálogo efímero

Consul no persiste datos en disco. Tras un reinicio, las instancias vuelven a registrarse en unos 20 s y no quedan entradas obsoletas.

## Seguridad (S1–S5)

- **S2, Reverse Proxy:** `consul` no publica puertos al host ni habilita su interfaz web.
- **S3, Network Segmentation:** `consul` está únicamente en `gateway_net` (`internal: true`). No es alcanzable desde `reverse-proxy`, los frontends, `moderation` ni `email`, y él no alcanza `redis`, `rabbitmq` ni `auth-db`.
- **Riesgo aceptado:** la API de Consul no exige autenticación (ACL) dentro de `gateway_net`. Un servicio comprometido en esa red podría alterar el catálogo.

## Impacto en las vistas

- **C&C:** nuevo componente `consul` (Service Registry). Conectores HTTP: registro y baja desde los 7 servicios hacia `consul`; healthcheck `GET /health` de `consul` hacia ellos; consulta de instancias desde `api-gateway` hacia `consul`. Los conectores del gateway hacia los servicios se resuelven con `lb://`.
- **Despliegue:** nuevo contenedor `consul` (`hashicorp/consul:1.20`) en `gateway_net`, sin puertos publicados ni volumen persistente.
- **Capas:** `Service Discovery & LoadBalancer` en T3 (`api-gateway`) y `Consul Service Registry` en T5, utilizado desde T3 y T4.

## Verificación

```bash
docker compose up --build --wait
./scripts/test-service-discovery.sh
```
