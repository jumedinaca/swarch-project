# Re-verificación de Seguridad en Prototipo 4 — Escenarios S1 y S2

> Borrador para la sección *Security Regression & Guarantee (P3 → P4)* de `p4_2F.md` — Responsable: Persona 3 (P4).

## Alcance y Riesgos de Regresión Evaluados

La evolución arquitectónica del Prototipo 4 introduce cambios directos en el borde Nginx y nuevos contenedores de infraestructura interna que podrían comprometer los escenarios de seguridad **S1 (*Secure Channel Pattern*)** y **S2 (*Reverse Proxy Pattern*)** certificados en el Prototipo 3:

1. **Balanceo de carga L7 en `nginx/` (P&S Escenario 1):** adición de `nginx/conf.d/upstreams.conf` (`upstream gateway_cluster` con `least_conn`, `keepalive 64` y `resolve`), actualización de `nginx/snippets/api-locations.conf` (`proxy_next_upstream`, cabeceras `Connection` HTTP/1.1 y soporte WebSocket `/api/ws`) y extensión del formato `access_log` en `nginx/nginx.conf`.
2. **Compresión HTTP en el borde (P&S Escenario 2):** incorporación modular de `nginx/conf.d/gzip.conf` para payloads `application/json` y `application/geo+json` sin alterar `ssl.conf`, `hsts.conf`, `security-headers.conf` ni `client_max_body_size 6M`.
3. **Nuevos contenedores internos de P4 (Rel Escenarios 1, 2 y 3):** incorporación de `gateway-1` / `gateway-2` (`:8080`), `consul` (`:8500`), `auth-db-primary` / `auth-db-replica` (`:5432`) y `messages-db-primary` / `messages-db-replica` (`:5432`), verificando que ninguno exponga puertos accidentales al *host*.

---

## Matriz de Re-validación (S1 y S2)

| Escenario P3 | Qué podría afectarse en P4 | Suite Ejecutada | Resultado en P4 | Estado |
| :--- | :--- | :--- | :--- | :---: |
| **S1 — Secure Channel Pattern** | Terminación TLS 1.2/1.3, cifrados AEAD con *Forward Secrecy*, redirección `301` HTTP → HTTPS, cabecera HSTS y *upgrade* `wss://` hacia `gateway_cluster`. | `./scripts/test-secure-channel.sh --require-live` | **`21 PASS, 0 FAIL`** | ✅ Sin regresión |
| **S2 — Reverse Proxy Pattern** | Exposición accidental de `gateway-1/2` (`:8080`), `consul` (`:8500`) o réplicas de BD (`:5432`); ocultamiento de `Server`/`X-Powered-By`, cabeceras de endurecimiento y tope `6 MB` (`413`). | `./scripts/test-reverse-proxy.sh` + auditoría `docker ps` | **`EXPUESTO: 0, MITIGADO: 10, FALLA: 0`** (`8/8 OK`, único ingreso `:80/:443`) | ✅ Sin regresión |
| **Integridad E2E sobre HTTPS + Replicación** | Cookies `HttpOnly; Secure` en SSR, `avatarUrl` HTTPS sin *Mixed Content*, CORS y replicación WAL en vivo de registros reales. | `node scripts/smoke-test.mjs --insecure` | **`52 / 52 OK`** + paridad exacta de LSN primario/réplica | ✅ Sin regresión |

---

## Evidencia de Ejecución en Vivo

### 1. Escenario S1 — `./scripts/test-secure-channel.sh --require-live`

Ejecutado contra el contenedor `reverse-proxy` activo balanceando hacia `gateway-1` y `gateway-2`:

```text
1. Certificados X.509v3 y Cadena de Confianza Local
  ✓ PASS  Archivos TLS presentes en nginx/certs/ (ca.pem, cert.pem, key.pem)
  ✓ PASS  Cadena criptografica valida: cert.pem firmado por la CA local (ca.pem)
  ✓ PASS  Certificado del servidor vigente (no expirado)
  ✓ PASS  Correspondencia criptografica entre clave publica (cert.pem) y privada (key.pem)
  ✓ PASS  Extension X.509v3 Subject Alternative Name cubre localhost, app.localhost, profile.localhost y 127.0.0.1

2. Directivas de Seguridad TLS, HSTS y Redireccion en nginx/
  ✓ PASS  nginx/conf.d/ssl.conf habilita exclusivamente TLSv1.2 y TLSv1.3
  ✓ PASS  Protocolos obsoletos (SSLv2, SSLv3, TLSv1.0, TLSv1.1) deshabilitados
  ✓ PASS  Suites de cifrado AEAD con Forward Secrecy (ECDHE + AES-GCM / ChaCha20-Poly1305) en nginx/conf.d/ssl.conf
  ✓ PASS  Cabecera HSTS (Strict-Transport-Security) configurada con 'always' en nginx/snippets/hsts.conf
  ✓ PASS  Redireccion obligatoria HTTP (:80) -> HTTPS (:443) (301 Moved Permanently) en nginx/sites/http.conf
  ✓ PASS  Soporte de terminacion TLS para WebSockets seguros (wss:// -> /api/ws) en nginx/snippets/api-locations.conf

3. Pruebas en Vivo del Canal TLS (Redireccion 301, TLS 1.2/1.3, HSTS y WSS)
  ✓ PASS  Redireccion HTTP -> HTTPS activa: GET http://localhost:80/api/messages/nearby?lat=4.6371&lng=-74.0834&radius=500 -> 301 Location: https://localhost/api/messages/nearby?lat=4.6371&lng=-74.0834&radius=500
  ✓ PASS  Respuesta HTTPS exitosa en https://localhost:443/healthz (HTTP 200)
  ✓ PASS  Cabecera HSTS activa: Strict-Transport-Security: max-age=63072000; includeSubDomains; preload
  ✓ PASS  Handshake TLS 1.3 negociado y certificado verificado contra ca.pem (Cipher: TLS_AES_256_GCM_SHA384)
  ✓ PASS  Handshake TLS 1.2 negociado con Forward Secrecy (Cipher: ECDHE-RSA-AES256-GCM-SHA384)
  ✓ PASS  Rechazo de protocolo obsoleto TLS 1.1 verificado
  ✓ PASS  Rechazo de protocolo obsoleto TLS 1.0 verificado
  ✓ PASS  Rechazo de trafico HTTP plano sobre el puerto TLS :443 (status=400)
  ✓ PASS  Rechazo de conexion TLS sin ancla de confianza (CA) valida verificado
  ✓ PASS  Canal WebSocket seguro (wss://localhost:443/api/ws) protegido bajo TLS (HTTP 101)

Resultado Final: 21 PASS, 0 FAIL
```

### 2. Escenario S2 — `./scripts/test-reverse-proxy.sh` y Auditoría de Superficie en el *Host*

```text
Escenario 2 - Reverse Proxy Pattern
Perimetro detectado en https://localhost (Reverse Proxy activo)

1. Superficie de ataque (puertos publicados al host)
[MITIGADO] gateway no es accesible directamente en :8080 (conexion rechazada)
[MITIGADO] frontend no es accesible directamente en :8081 (conexion rechazada)
[MITIGADO] profile-web no es accesible directamente en :8082 (conexion rechazada)
[MITIGADO] existe un unico punto de entrada (https://localhost -> HTTP 200 en /healthz)

2. Cabeceras de seguridad HTTP
[MITIGADO] https://localhost/ envia X-Frame-Options, X-Content-Type-Options y Referrer-Policy
[MITIGADO] https://localhost/login envia X-Frame-Options, X-Content-Type-Options y Referrer-Policy

3. Divulgacion de tecnologia y version
[MITIGADO] https://localhost/ no revela version ni tecnologia (Server: nginx)
[MITIGADO] https://localhost/login no revela version ni tecnologia (Server: nginx)
[MITIGADO] https://localhost/api/messages/nearby?lat=4.6371&lng=-74.0834&radius=500 no revela version ni tecnologia (Server: nginx)

4. Limite de tamano de peticion
[MITIGADO] un cuerpo de 7 MB se rechaza en el borde (HTTP 413, no llega al microservicio)

5. Funcionamiento a traves del proxy
[OK]       app (Expo) en / responde a traves del proxy (https://localhost/ -> 200)
[OK]       profile-web (Next.js) en /login responde a traves del proxy (https://localhost/login -> 200)
[OK]       profile-web (Next.js) en /account responde a traves del proxy (https://localhost/account?demo=1 -> 200)
[OK]       API publica en /api responde a traves del proxy (https://localhost/api/messages/nearby?lat=4.6371&lng=-74.0834&radius=500 -> 200)
[OK]       recurso estatico de profile-web enrutado correctamente (/_next/static/... -> 200)
[OK]       recurso estatico de frontend enrutado correctamente (/_expo/static/... -> 200)
[OK]       el handshake WebSocket /api/ws llega al socket-gateway (HTTP 101 sin ticket)
[OK]       HTTP :80 redirige a HTTPS (HTTP 301)

Resumen
EXPUESTO: 0   MITIGADO: 10   FALLA: 0
Puntos de entrada publicados: 1 (reverse-proxy :80/:443)
```

Adicionalmente, la inspección de puertos de Docker sobre la totalidad de contenedores levantados confirma que **únicamente `geopicto-reverse-proxy-1` publica `:80->80/tcp` y `:443->443/tcp` al *host***; `gateway-1`, `gateway-2`, `consul` (`:8500`), `auth-db-primary`, `auth-db-replica`, `messages-db-primary`, `messages-db-replica` y los demás servicios carecen por completo de mapeos hacia el *host*, manteniendo intacta la superficie mínima de exposición de P3.

## Comandos de Reproducción

```bash
docker compose up --build -d --wait
./scripts/test-secure-channel.sh --require-live
./scripts/test-reverse-proxy.sh
```
