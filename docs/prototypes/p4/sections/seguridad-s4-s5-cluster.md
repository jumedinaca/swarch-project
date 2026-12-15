<!--
Re-verificación de seguridad S4 y S5 sobre el clúster del API Gateway para p4_2F.md.
Responsable: Persona 6 (P4). La numeración final la asigna quien compila p4_2F.md.
Evidencia generada con:
    NODE_EXTRA_CA_CERTS=nginx/certs/ca.pem node scripts/test-security-cluster.mjs
-->

##### Re-verificación de S4 (*Rate Limiting*) y S5 (*Token Revocation Blacklist*) en el clúster del *gateway*

**Qué podía romperse.** En P4 el API Gateway corre como `gateway-1` y `gateway-2` detrás del balanceador L7 de Nginx (`least_conn`). Si cada réplica guardara su propio estado de seguridad:
- un atacante tendría **el doble de cuota** (10 escrituras por réplica, 20 en total);
- un *token* revocado seguiría valiendo en la réplica que no vio el *logout*.

**Por qué no se rompe.** El diseño de P3 ya lo previó: el *Token Bucket* (script Lua atómico que lee `redis.call('TIME')`) y la lista negra (`auth:revoked:sid:<sid>`) viven en **Redis DB 1**, compartida por las dos réplicas a través de `redis_net`. Las réplicas no guardan en memoria ni cuotas ni revocaciones. El estado de los disyuntores de Rel 4 sí es local a cada réplica, pero no es estado de seguridad.

**Cómo se verificó.** `scripts/test-security-cluster.mjs` envía ráfagas paralelas marcadas en la URL y lee en el *access log* de Nginx (`upstream=`) qué réplica atendió cada petición. Luego ejecuta las suites de P3 (`test-token-revocation.mjs --mode on` y `test-rate-limit.mjs --mode protected`) contra el clúster.

| Verificación | Resultado en el clúster | Esperado |
| --- | --- | --- |
| Topología | `gateway-1` y `gateway-2` sanos | ambas réplicas en el *pool* |
| S4 — ráfaga de 24 `POST /api/messages` de un mismo usuario | `gateway-1`: 5 × 201 + 7 × 429; `gateway-2`: 5 × 201 + 7 × 429 → **10 × 201 en total** | ≤ 10 (cuota `message-write` global), no 10 por réplica |
| S4 — suite de P3 (`test-rate-limit.mjs --mode protected`) | escritura 10 × 201 / 20 × 429; fuerza bruta 24 × 429; `nearby` 74 × 429; otros usuarios siguen operando | pasa |
| S5 — token válido antes del *logout* | 200 en ambas réplicas | 200 |
| S5 — mismo token tras `POST /api/auth/logout` (12 peticiones paralelas) | `gateway-1`: 6 × 401; `gateway-2`: 6 × 401 | 401 en el 100 %, en ambas réplicas |
| S5 — suite de P3 (`test-token-revocation.mjs --mode on`) | 401 inmediato, clave en Redis con TTL ≤ vida restante del *token* | pasa |

**Evidencia** (`NODE_EXTRA_CA_CERTS=nginx/certs/ca.pem node scripts/test-security-cluster.mjs`, extracto):

```text
1. Topologia
OK   gateway-1 corriendo y sano
OK   gateway-2 corriendo y sano
2. S4 Rate Limiting: cuota global entre replicas
INFO rafaga de 24 POST /api/messages: 10 x 201, 14 x 429
INFO reparto por replica: {"gateway-1":{"201":5,"429":7},"gateway-2":{"201":5,"429":7}}
OK   la rafaga se repartio entre las dos replicas del gateway
OK   cuota global: pasaron 10 escrituras (<= 12), no 10 por replica
OK   el exceso recibio 429 Too Many Requests
OK   ambas replicas aplicaron el limite (ambas respondieron 429)
3. S5 Token Revocation: blacklist global entre replicas
OK   antes del logout el token sirve en las dos replicas
OK   logout
INFO tras el logout: {"gateway-1":{"401":6},"gateway-2":{"401":6}}
OK   tras el logout, el token revocado recibe 401 en TODAS las peticiones
OK   el rechazo ocurre en las dos replicas (blacklist compartida en Redis)
4. node scripts/test-token-revocation.mjs --mode on
...
Escenario 5 verificado
OK   scripts/test-token-revocation.mjs --mode on pasa sobre el clúster
4. node scripts/test-rate-limit.mjs --mode protected
...
Escenario 4 verificado: la contramedida corta los ataques con 429 y el servicio sigue disponible
OK   scripts/test-rate-limit.mjs --mode protected pasa sobre el clúster
S4 y S5 se mantienen en el clúster del gateway.
```

**Interacción con el Circuit Breaker (Rel 4).** Los rechazos de seguridad no abren disyuntores: `JwtAuth` (401) y `RateLimit` (429) se ejecutan antes del filtro `CircuitBreaker`, que es el último de cada ruta (verificado en `CircuitBreakerTests.rejectedByJwtAuthDoesNotCountForTheBreaker`). Así, un ataque de fuerza bruta o de *token replay* no puede dejar fuera de servicio una ruta sana.
