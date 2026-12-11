# Guía Rápida — Probar GeoPicto APK en Celular Android

Guía corta para ejecutar la demo con el **APK nativo (`com.geopicto.app`)** conectado por **HTTPS (TLS 1.3)** a `reverse-proxy` mediante túnel USB (`adb reverse`).

---

## 1. Uso diario / en cada sustentación (APK ya instalado)

### Paso 1 — Levantar el backend en tu Mac
Abre **Docker Desktop** y ejecuta desde la raíz del repositorio:

```bash
docker compose up -d --wait
```

Verifica que los 25 contenedores estén `Up (healthy)`:

```bash
docker compose ps
```

### Paso 2 — Conectar el celular por USB y activar el túnel
Conecta el celular Android con **Depuración por USB** activa (*Opciones de desarrollador*) y ejecuta:

```bash
adb devices
adb reverse tcp:8443 tcp:443
```

*(Sin `sudo`. En Android sin root no se puede usar `:443`, por eso el APK apunta a `https://localhost:8443` y `adb reverse` lo redirige a `reverse-proxy:443` en tu Mac).*

Puedes comprobar que el túnel quedó activo con:

```bash
adb reverse --list
# Debe mostrar: UsbFfs tcp:8443 tcp:443
```

### Paso 3 — Abrir la app y mostrar el tráfico en vivo
1. Abre **GeoPicto** en el celular (inicia sesión, consulta el mapa o publica un mensaje).
2. En tu Mac, muestra al profesor las peticiones TLS llegando en vivo:

```bash
docker compose logs -f reverse-proxy gateway auth
```

Verás peticiones con `okhttp/4.9.2` pasando por `reverse-proxy` → `gateway` → microservicios (sin tocar `frontend`).

---

## 2. Reinstalar el APK ya compilado (si lo desinstalaste o cambias de celular)

```bash
adb install -r frontend/mobile/android/app/build/outputs/apk/release/app-release.apk
adb reverse tcp:8443 tcp:443
```

---

## 3. Recompilar el APK (solo si cambiaste código en `frontend/mobile` o regeneraste `nginx/certs/ca.pem`)

```bash
# 1. Actualizar la CA embebida si regeneraste nginx/certs/ca.pem
cp nginx/certs/ca.pem frontend/mobile/android/app/src/main/res/raw/geopicto_ca.pem

# 2. Recompilar bundle JS + APK release e instalar en el celular
cd frontend/mobile/android && \
export JAVA_HOME=/opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home && \
export ANDROID_HOME="$HOME/Library/Android/sdk" && \
export PATH="$JAVA_HOME/bin:$ANDROID_HOME/platform-tools:$PATH" && \
export EXPO_PUBLIC_API_GATEWAY_URL="https://localhost:8443" && \
export EXPO_PUBLIC_USE_MOCK_DATA="false" && \
rm -rf app/build/generated/assets/react app/build/intermediates/assets/release app/build/outputs/apk/release ../.expo "${TMPDIR:-/tmp}"/metro-cache && \
./gradlew :app:createBundleReleaseJsAndAssets :app:assembleRelease -PreactNativeArchitectures=arm64-v8a,armeabi-v7a --no-daemon && \
adb install -r app/build/outputs/apk/release/app-release.apk && \
adb reverse tcp:8443 tcp:443
```

---

## 4. Problemas frecuentes

| Síntoma | Causa y solución |
| --- | --- |
| `adb devices` sale vacío o `unauthorized` | Revisa el cable (que sea de datos), activa *Depuración por USB* y acepta el aviso *"Permitir depuración USB"* en la pantalla del celular. |
| `adb: error: cannot bind listener: Permission denied` | Intentaste usar `:443` en el celular. Usa siempre `adb reverse tcp:8443 tcp:443` (sin `sudo`). |
| La app no conecta tras reconectar el cable | Cada vez que desconectas el USB se borra el túnel; vuelve a correr `adb reverse tcp:8443 tcp:443`. |
| Error de certificado TLS tras regenerar certificados | Si ejecutaste `./scripts/generate-certs.sh --force`, repite la sección **3** para embeber la nueva `ca.pem` en el APK. |
