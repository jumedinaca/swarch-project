#!/usr/bin/env node
// P4 — Reliability Escenario 4: Circuit Breaker Pattern (Resilience4j + Fallbacks).
//
// Con el sistema levantado (`docker compose up`), inyecta una falla en un
// microservicio y verifica, a traves del reverse proxy y de las dos replicas
// del API Gateway, el ciclo completo del disyuntor:
//
//   0. Linea base   -> el servicio responde 200 y los disyuntores estan CLOSED.
//   1. Falla        -> `docker compose pause <servicio>` (latencia extrema: el
//                      contenedor acepta conexiones pero nunca responde) o
//                      `docker compose stop` con --fault stop (caida).
//   2. CLOSED->OPEN -> ninguna peticion queda colgada: el TimeLimiter (3 s)
//                      responde el fallback 503 + Retry-After y, con >= 50 %
//                      de fallos en la ventana, el disyuntor de CADA replica
//                      del gateway pasa a OPEN.
//   3. OPEN         -> fallo rapido: el gateway responde sin llamar al
//                      servicio (p95 < 50 ms medido con urt= del access log de
//                      Nginx, casi todo es la consulta de la lista negra S5 en
//                      Redis). Las demas rutas siguen sanas (sin cascada).
//   4. Recuperacion -> se restaura el servicio; pasados 10 s el disyuntor va a
//                      HALF_OPEN, deja pasar 3 llamadas de prueba y vuelve a
//                      CLOSED solo.
//
// Uso:
//   node scripts/test-circuit-breaker.mjs [--gateway https://localhost] [--insecure]
//        [--service reputation] [--fault pause|stop] [--json <archivo>]
//
//   --service   servicio de Compose a fallar: reputation (por defecto) o rating.
//               Son de una sola instancia: con un clúster (messages-1/2) el
//               Load Balancer ya enviaria el trafico a la instancia sana.
//   --fault     pause (por defecto, servicio colgado) o stop (servicio caido).
//
//   Para verificar el certificado de la CA local (scripts/generate-certs.sh):
//     NODE_EXTRA_CA_CERTS=nginx/certs/ca.pem node scripts/test-circuit-breaker.mjs
//   Con el certificado autofirmado temporal, usa --insecure (o -k).
//
// El servicio se restaura siempre al terminar, aunque la prueba falle o se
// interrumpa con Ctrl+C. Termina con codigo 1 si alguna verificacion falla.

import { execFileSync } from 'node:child_process';
import { mkdir, writeFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const args = process.argv.slice(2);
const option = (name, fallback) => {
  const index = args.indexOf(name);
  return index >= 0 ? args[index + 1] : fallback;
};

if (args.includes('--insecure') || args.includes('-k')) {
  process.env.NODE_TLS_REJECT_UNAUTHORIZED = '0';
}

const GATEWAY = option('--gateway', process.env.PUBLIC_URL || 'https://localhost').replace(/\/$/, '');
const SERVICE = option('--service', 'reputation');
const FAULT = option('--fault', 'pause');
const JSON_OUT = option('--json', null);
const REPLICAS = ['gateway-1', 'gateway-2'];
const RUN_ID = `cb${Date.now().toString(36)}`;

// Ruta protegida de cada servicio y nombre de su disyuntor en application.yml.
const TARGETS = {
  reputation: { breaker: 'reputation', path: '/api/reputation/me' },
  rating: { breaker: 'rating', path: '/api/ratings/messages/00000000-0000-4000-8000-000000000000' },
};
const TARGET = TARGETS[SERVICE];
if (!TARGET) {
  console.error(`Servicio no soportado: ${SERVICE}. Usa --service ${Object.keys(TARGETS).join('|')}.`);
  process.exit(2);
}
if (!['pause', 'stop'].includes(FAULT)) {
  console.error(`Falla no soportada: ${FAULT}. Usa --fault pause|stop.`);
  process.exit(2);
}

// Umbrales del escenario (ver resilience4j en gateway/src/main/resources/application.yml).
// Con el disyuntor abierto el gateway no llama al servicio, pero la peticion
// sigue pasando antes por JwtAuth, que consulta la lista negra en Redis (S5).
// Ese viaje a Redis domina el tiempo (varios ms en Docker Desktop), asi que se
// exige p95 < 50 ms y se reporta aparte el piso del gateway sin Redis (401).
const OPEN_FAST_MS = 50; // tiempo del gateway con el disyuntor abierto (p95)
const TIME_LIMIT_MS = 3000; // TimeLimiter
const NGINX_READ_TIMEOUT_MS = 60000; // lo que esperaria el cliente sin disyuntor

let failures = 0;
const report = { runId: RUN_ID, service: SERVICE, fault: FAULT, phases: {} };

function check(name, condition, detail = '') {
  console.log(`${condition ? 'OK  ' : 'FAIL'} ${name}${!condition && detail ? ` -> ${detail}` : ''}`);
  if (!condition) failures += 1;
  return condition;
}

const info = (text) => console.log(`INFO ${text}`);
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const percentile = (values, p) => {
  if (values.length === 0) return NaN;
  const sorted = [...values].sort((a, b) => a - b);
  return sorted[Math.min(sorted.length - 1, Math.ceil((p / 100) * sorted.length) - 1)];
};
const fmt = (ms) => (Number.isFinite(ms) ? `${ms.toFixed(1)} ms` : 'n/a');

function compose(...composeArgs) {
  return execFileSync('docker', ['compose', ...composeArgs], {
    cwd: ROOT,
    encoding: 'utf-8',
    stdio: ['ignore', 'pipe', 'pipe'],
  });
}

// --- Estado de los disyuntores (actuator interno de cada replica) ----------

function breakerState(replica) {
  try {
    const out = compose('exec', '-T', replica, 'wget', '-qO-', 'http://127.0.0.1:8080/actuator/circuitbreakers');
    const data = JSON.parse(out);
    return data.circuitBreakers?.[TARGET.breaker]?.state ?? 'CLOSED';
  } catch (error) {
    return `ERROR(${error.message.split('\n')[0]})`;
  }
}

const states = () => Object.fromEntries(REPLICAS.map((r) => [r, breakerState(r)]));
const showStates = (s) => REPLICAS.map((r) => `${r}=${s[r]}`).join(' ');

// --- Peticiones ------------------------------------------------------------

async function request(path, { token, phase, n, method = 'GET', body } = {}) {
  const sep = path.includes('?') ? '&' : '?';
  const url = `${GATEWAY}${path}${phase ? `${sep}cb=${RUN_ID}-${phase}-${n}` : ''}`;
  const started = performance.now();
  try {
    const response = await fetch(url, {
      method,
      headers: {
        ...(token ? { Authorization: `Bearer ${token}` } : {}),
        ...(body ? { 'Content-Type': 'application/json' } : {}),
      },
      body: body ? JSON.stringify(body) : undefined,
      signal: AbortSignal.timeout(NGINX_READ_TIMEOUT_MS + 5000),
    });
    const text = await response.text();
    let data = null;
    try {
      data = text ? JSON.parse(text) : null;
    } catch {
      data = text;
    }
    return {
      status: response.status,
      data,
      ms: performance.now() - started,
      retryAfter: response.headers.get('retry-after'),
      breaker: response.headers.get('x-circuit-breaker'),
      breakerState: response.headers.get('x-circuit-breaker-state'),
    };
  } catch (error) {
    return { status: 0, data: null, ms: performance.now() - started, error: error.message };
  }
}

// Tiempo del gateway (urt=) de las peticiones de una fase, segun Nginx.
function upstreamTimes(phase) {
  let log = '';
  try {
    log = compose('logs', '--no-log-prefix', '--since', '10m', 'reverse-proxy');
  } catch {
    return [];
  }
  return log
    .split('\n')
    .filter((line) => line.includes(`cb=${RUN_ID}-${phase}-`))
    .map((line) => {
      const urt = line.match(/urt=([\d.]+)/);
      const upstream = line.match(/upstream=(\S+)/);
      return { ms: urt ? Number(urt[1]) * 1000 : NaN, upstream: upstream?.[1] ?? '' };
    })
    .filter((entry) => Number.isFinite(entry.ms));
}

// --- Inyeccion y restauracion de la falla ----------------------------------

let faultActive = false;

function injectFault() {
  compose(FAULT, SERVICE);
  faultActive = true;
}

function restore() {
  if (!faultActive) return;
  try {
    compose(FAULT === 'pause' ? 'unpause' : 'start', SERVICE);
  } catch (error) {
    console.error(`No se pudo restaurar ${SERVICE}: ${error.message}`);
  }
  faultActive = false;
}

for (const signal of ['SIGINT', 'SIGTERM']) {
  process.on(signal, () => {
    restore();
    process.exit(130);
  });
}

async function register() {
  const name = `cb${Date.now().toString(36)}`;
  const res = await request('/api/auth/register', {
    method: 'POST',
    body: { username: name, email: `${name}@geopicto.org`, password: 'secreto123' },
  });
  return res.data?.data?.token;
}

// --- Fases -----------------------------------------------------------------

async function main() {
  console.log(`Circuit Breaker — servicio: ${SERVICE} (${FAULT}), disyuntor: ${TARGET.breaker}, gateway: ${GATEWAY}\n`);

  // 0. Linea base
  console.log('0. Linea base');
  const token = await register();
  if (!check('registro de usuario de prueba', !!token)) return;

  const baseline = await request(TARGET.path, { token, phase: 'base', n: 0 });
  check(`${TARGET.path} responde sin el disyuntor de por medio`, baseline.status !== 503 && baseline.status > 0, `status ${baseline.status}`);
  const before = states();
  check(`disyuntores CLOSED en las dos replicas (${showStates(before)})`, REPLICAS.every((r) => before[r] === 'CLOSED'));
  report.phases.baseline = { status: baseline.status, states: before };

  // 1-2. Falla y apertura
  console.log(`\n1. Falla: docker compose ${FAULT} ${SERVICE}`);
  injectFault();
  const failing = [];
  let opened = states();
  for (let batch = 0; batch < 6 && !REPLICAS.every((r) => opened[r] === 'OPEN'); batch++) {
    // Lotes en paralelo: Nginx (least_conn) reparte entre gateway-1 y gateway-2.
    const results = await Promise.all(
      Array.from({ length: 10 }, (_, i) => request(TARGET.path, { token, phase: 'fail', n: batch * 10 + i }))
    );
    failing.push(...results);
    opened = states();
    info(`lote ${batch + 1}: ${results.map((r) => r.status).join(' ')} | ${showStates(opened)}`);
  }

  console.log('\n2. CLOSED -> OPEN');
  const slowest = Math.max(...failing.map((r) => r.ms));
  const allFallback = failing.every((r) => r.status === 503 && r.data?.degraded === true);
  check('toda peticion fallida recibe el fallback 503 con degraded: true', allFallback,
    [...new Set(failing.map((r) => r.status))].join(','));
  check('el fallback incluye Retry-After', failing.every((r) => r.status !== 503 || r.retryAfter), '');
  check(`ninguna peticion queda colgada: la mas lenta tardo ${fmt(slowest)} (TimeLimiter ${TIME_LIMIT_MS} ms, sin disyuntor hasta ${NGINX_READ_TIMEOUT_MS / 1000} s)`,
    slowest < TIME_LIMIT_MS + 1500);
  check(`el disyuntor se abre en las dos replicas (${showStates(opened)})`, REPLICAS.every((r) => opened[r] === 'OPEN'));
  const reasons = failing.reduce((acc, r) => ({ ...acc, [r.data?.reason ?? r.status]: (acc[r.data?.reason ?? r.status] ?? 0) + 1 }), {});
  info(`causas reportadas por el fallback: ${JSON.stringify(reasons)}`);
  report.phases.opening = { requests: failing.length, slowestMs: slowest, reasons, states: opened };

  // 3. OPEN: fallo rapido y aislamiento
  console.log('\n3. OPEN: fallo rapido y sin cascada');
  const fast = [];
  for (let i = 0; i < 40; i++) {
    fast.push(await request(TARGET.path, { token, phase: 'open', n: i }));
  }
  check('con el disyuntor abierto todas responden 503 por circuit_open',
    fast.every((r) => r.status === 503 && r.data?.reason === 'circuit_open' && r.breakerState === 'OPEN'),
    [...new Set(fast.map((r) => `${r.status}/${r.data?.reason}`))].join(','));
  await sleep(1000); // deja que el access log llegue a docker logs
  const gatewayTimes = upstreamTimes('open');
  const gatewayP50 = percentile(gatewayTimes.map((e) => e.ms), 50);
  const gatewayP95 = percentile(gatewayTimes.map((e) => e.ms), 95);
  const replicasUsed = new Set(gatewayTimes.map((e) => e.upstream)).size;
  const clientP50 = percentile(fast.map((r) => r.ms), 50);
  const clientP95 = percentile(fast.map((r) => r.ms), 95);
  check(`fallo rapido en el gateway: p50 ${fmt(gatewayP50)}, p95 ${fmt(gatewayP95)} (< ${OPEN_FAST_MS} ms, urt= de Nginx)`,
    gatewayTimes.length > 0 && gatewayP95 < OPEN_FAST_MS, `${gatewayTimes.length} lineas en el log`);
  info(`tiempo total visto por el cliente (TLS + proxy + gateway): p50 ${fmt(clientP50)}, p95 ${fmt(clientP95)}`);

  // Piso del gateway: la misma ruta sin token. JwtAuth responde 401 sin ir a
  // Redis ni al disyuntor; la diferencia con lo anterior es la lista negra
  // (Redis) mas el disyuntor y el fallback.
  for (let i = 0; i < 40; i++) await request(TARGET.path, { phase: 'floor', n: i });
  await sleep(1000);
  const floorTimes = upstreamTimes('floor').map((e) => e.ms);
  const floorP50 = percentile(floorTimes, 50);
  info(`piso del gateway sin Redis ni disyuntor (401 sin token): p50 ${fmt(floorP50)}, p95 ${fmt(percentile(floorTimes, 95))}`);
  info(`replicas del gateway que respondieron el fallo rapido: ${replicasUsed}`);

  const nearby = await request('/api/messages/nearby?lat=4.6371&lng=-74.0834&radius=500', { phase: 'iso', n: 0 });
  check(`otra ruta (GET /api/messages/nearby) sigue sana: ${nearby.status} en ${fmt(nearby.ms)}`, nearby.status === 200);
  const profile = await request('/api/profiles/me', { token, phase: 'iso', n: 1 });
  check(`otra ruta protegida (GET /api/profiles/me) sigue sana: ${profile.status} en ${fmt(profile.ms)}`, profile.status === 200);
  report.phases.open = {
    requests: fast.length,
    gatewayP50Ms: gatewayP50,
    gatewayP95Ms: gatewayP95,
    gatewayFloorP50Ms: floorP50,
    clientP50Ms: clientP50,
    clientP95Ms: clientP95,
    otherRoutes: { nearby: nearby.status, profile: profile.status },
  };

  // 4. Recuperacion automatica
  console.log(`\n4. Recuperacion: docker compose ${FAULT === 'pause' ? 'unpause' : 'start'} ${SERVICE}`);
  restore();
  const seen = Object.fromEntries(REPLICAS.map((r) => [r, [opened[r]]]));
  const started = Date.now();
  let recovered = false;
  let last;
  while (Date.now() - started < 120000) {
    // Peticiones en paralelo para que ambas replicas reciban llamadas de prueba.
    const probes = await Promise.all([0, 1].map((i) => request(TARGET.path, { token, phase: 'recover', n: `${Date.now()}-${i}` })));
    last = probes[probes.length - 1];
    const now = states();
    for (const r of REPLICAS) {
      if (seen[r].at(-1) !== now[r]) seen[r].push(now[r]);
    }
    if (probes.every((p) => p.status !== 503) && REPLICAS.every((r) => now[r] === 'CLOSED')) {
      recovered = true;
      break;
    }
    await sleep(1000);
  }
  const seconds = ((Date.now() - started) / 1000).toFixed(1);
  for (const r of REPLICAS) {
    info(`${r}: ${seen[r].join(' -> ')}`);
  }
  check(`el servicio vuelve a responder y los disyuntores se cierran solos en ${seconds} s`, recovered,
    `ultimo status ${last?.status}`);
  check('las replicas pasaron por HALF_OPEN antes de cerrarse', REPLICAS.some((r) => seen[r].includes('HALF_OPEN')),
    REPLICAS.map((r) => `${r}: ${seen[r].join('->')}`).join('; '));
  report.phases.recovery = { seconds: Number(seconds), transitions: seen, recovered };
}

try {
  await main();
} catch (error) {
  console.error(`test-circuit-breaker: ${error.message}`);
  failures += 1;
} finally {
  restore();
}

report.failures = failures;
if (JSON_OUT) {
  await mkdir(dirname(JSON_OUT), { recursive: true });
  await writeFile(JSON_OUT, `${JSON.stringify(report, null, 2)}\n`);
  console.log(`\nReporte JSON: ${JSON_OUT}`);
}
console.log(failures === 0 ? '\nCircuit Breaker verificado: CLOSED -> OPEN -> HALF_OPEN -> CLOSED.' : `\n${failures} verificacion(es) fallaron.`);
process.exit(failures === 0 ? 0 : 1);
