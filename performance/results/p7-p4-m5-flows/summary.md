# Resultados por flujo — p7-p4-m5-flows

Destino: `https://localhost`

| Flujo | Carga | Req | RPS | p50 | p90 | p95 | p99 | Error real | 429 | Checks |
| :-- | :-- | --: | --: | --: | --: | --: | --: | --: | --: | --: |
| Flujo 1 — Nearby (PostGIS) | 50 VUs | 1509 | 48.51 | 3.71 ms | 17.6 ms | 26.27 ms | 68.06 ms | 0 % | 0 % | 100 % |
| Flujo 2 — Escritura + RabbitMQ | 50 VUs | 1510 | 42.46 | 2.56 ms | 4.07 ms | 6.28 ms | 111.52 ms | 0 % | 0 % | 100 % |
| Flujo 3 — Login (Argon2id) | 50 VUs | 1341 | 43.03 | 88.77 ms | 232.72 ms | 316.37 ms | 1140.36 ms | 0 % | 0 % | 100 % |
| Flujo 4 — GraphQL + MongoDB | 50 VUs | 1512 | 42.64 | 5.8 ms | 9.18 ms | 12.14 ms | 146.2 ms | 0 % | 0 % | 100 % |
| Mixto (50/20/20/10) | 50 VUs | 1708 | 47.48 | 5.81 ms | 97.15 ms | 150.61 ms | 222.41 ms | 0 % | 0 % | 100 % |

## Métricas específicas

- **Flujo 1 — Nearby (PostGIS):** resultados por consulta: media 67, p95 100; payload medio 27 KB.
- **Flujo 2 — Escritura + RabbitMQ:** POST /messages p95 6.29 ms; PUT /ratings p95 6.2 ms; publicación asíncrona (moderación vía RabbitMQ): p50 253 ms, p95 258.25 ms.
- **Flujo 3 — Login (Argon2id):** login correcto p95 320.82 ms; login rechazado p95 299.95 ms.
- **Flujo 4 — GraphQL + MongoDB:** errores GraphQL 0 %.
- **Mixto (50/20/20/10):** resultados por consulta: media 72.6, p95 100; payload medio 29.3 KB; POST /messages p95 4.87 ms; PUT /ratings p95 10.75 ms; login correcto p95 94.47 ms; login rechazado p95 50.27 ms; errores GraphQL 0 %; nearby p95 31.16 ms; write p95 6.41 ms; auth p95 93.36 ms; graphql p95 17.75 ms.

_Error real_ = timeouts, 408 y 5xx. Los 429 (rate limiting) se reportan aparte porque son una defensa, no saturación.
