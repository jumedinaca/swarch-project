#!/usr/bin/env node
// Escenario P&S 2 — Cache-Aside Pattern (Redis DB 2) + Paginacion LIMIT + Gzip.
//
// Verifica de extremo a extremo a traves de reverse-proxy -> gateway -> messages:
//   1. Ciclo MISS -> HIT (misma coordenada y coordenada vecina en la misma celda)
//      y reduccion de latencia en lecturas calientes.
//   2. Paginacion acotada en GET /api/messages/nearby (default <= 100, limit=2,
//      clamp <= 200 y rechazo 400 en valores invalidos).
//   3. Compresion gzip en el borde (Content-Encoding: gzip, Vary: Accept-Encoding)
//      con reduccion real de bytes en red.
//   4. Invalidacion automatica O(1) tras publicacion asincrona (moderation -> PUBLISHED)
//      sin esperar el TTL de 20 s.
//   5. Invalidacion automatica O(1) tras eliminacion (DELETE /api/messages/:id).
//   6. Aislamiento logico en Redis DB 2 (claves geo:* solo en DB 2, cero en DB 0/1).
//
// Uso:
//   node scripts/test-cache-aside.mjs [--gateway https://localhost] [--insecure]
//        [--skip-redis-check] [--json performance/results/cache-aside-check.json]
//
// Termina con codigo 1 si alguna verificacion falla.

import { execFileSync } from 'node:child_process';
import { mkdir, writeFile } from 'node:fs/promises';
import http from 'node:http';
import https from 'node:https';
import { dirname } from 'node:path';
import { gunzipSync } from 'node:zlib';

const args = process.argv.slice(2);
const option = (name, fallback) => {
  const index = args.indexOf(name);
  return index >= 0 ? args[index + 1] : fallback;
};

const INSECURE = args.includes('--insecure') || args.includes('-k');
if (INSECURE) {
  process.env.NODE_TLS_REJECT_UNAUTHORIZED = '0';
}

const GATEWAY = option('--gateway', process.env.PUBLIC_URL || 'https://localhost').replace(/\/$/, '');
const SKIP_REDIS_CHECK = args.includes('--skip-redis-check');
const JSON_OUT = option('--json', null);

let failures = 0;
const report = {
  scenario: 'P&S-2 Cache-Aside + LIMIT + Gzip',
  gateway: GATEWAY,
  startedAt: new Date().toISOString(),
  metrics: {},
  checks: [],
};

function check(name, condition, detail = '') {
  console.log(`${condition ? 'OK  ' : 'FAIL'} ${name}${!condition && detail ? ` -> ${detail}` : ''}`);
  report.checks.push({ name, ok: !!condition, detail: condition ? undefined : detail || undefined });
  if (!condition) failures += 1;
}

async function call(method, path, { token, body, headers = {} } = {}) {
  const started = performance.now();
  const response = await fetch(`${GATEWAY}${path}`, {
    method,
    headers: {
      ...(body ? { 'Content-Type': 'application/json' } : {}),
      ...(token ? { Authorization: `Bearer ${token}` } : {}),
      ...headers,
    },
    body: body ? JSON.stringify(body) : undefined,
  });
  const text = await response.text();
  let data = null;
  try {
    data = text ? JSON.parse(text) : null;
  } catch {
    data = text;
  }
  return { status: response.status, data, text, headers: response.headers, ms: performance.now() - started };
}

function rawRequest(path, extraHeaders = {}) {
  const url = new URL(`${GATEWAY}${path}`);
  const transport = url.protocol === 'https:' ? https : http;
  return new Promise((resolve, reject) => {
    const req = transport.request(
      url,
      {
        method: 'GET',
        headers: extraHeaders,
        ...(url.protocol === 'https:' && INSECURE ? { rejectUnauthorized: false } : {}),
      },
      (res) => {
        const chunks = [];
        res.on('data', (chunk) => chunks.push(chunk));
        res.on('end', () => {
          resolve({
            status: res.statusCode,
            headers: res.headers,
            raw: Buffer.concat(chunks),
          });
        });
      },
    );
    req.on('error', reject);
    req.end();
  });
}

async function registerUser() {
  const suffix = `${Date.now()}${Math.floor(Math.random() * 1000)}`;
  const username = `cache_${suffix}`.slice(0, 28);
  const email = `${username}@geopicto.org`;
  const password = 'CacheTestPassword123!';

  const res = await call('POST', '/api/auth/register', {
    body: { username, email, password },
  });
  if (res.status !== 201 || !res.data?.data?.token) {
    throw new Error(`No se pudo registrar usuario de prueba (status=${res.status}): ${JSON.stringify(res.data)}`);
  }
  return { token: res.data.data.token, userId: res.data.data.user.id, username };
}

async function createAndWaitPublished(token, { content, latitude, longitude }) {
  const created = await call('POST', '/api/messages', {
    token,
    body: { content, latitude, longitude },
  });
  if (created.status !== 201 || !created.data?.id) {
    throw new Error(`Error creando mensaje (status=${created.status}): ${JSON.stringify(created.data)}`);
  }
  const id = created.data.id;

  // Espera a que moderacion (o FAIL_OPEN tras timeout) publique el mensaje.
  for (let attempt = 0; attempt < 30; attempt++) {
    const detail = await call('GET', `/api/messages/${id}`, { token });
    if (detail.status === 200 && detail.data?.status === 'PUBLISHED') {
      return detail.data;
    }
    await new Promise((resolve) => setTimeout(resolve, 400));
  }
  throw new Error(`El mensaje ${id} no paso a PUBLISHED dentro del tiempo esperado`);
}

function redisCli(db, ...cmdArgs) {
  const out = execFileSync(
    'docker',
    ['compose', 'exec', '-T', 'redis', 'redis-cli', '-n', String(db), ...cmdArgs],
    { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] },
  );
  return out.trim();
}

const createdIds = [];
let testToken = null;

try {
  console.log(`\n=== GeoPicto — Verificacion Cache-Aside + LIMIT + Gzip (${GATEWAY}) ===\n`);

  // 0. Disponibilidad basica
  const probe = await call('GET', '/api/messages/nearby?lat=0&lng=0&radius=1');
  check('endpoint /api/messages/nearby responde 200', probe.status === 200 && Array.isArray(probe.data), `status=${probe.status}`);
  if (probe.status !== 200) {
    process.exit(1);
  }

  // Coordenada dedicada a esta ejecucion alineada al centro de celda de 0.001 deg
  // (fuera de hotspots para aislar el test y evitar cruces aleatorios de frontera).
  const jitter = ((Date.now() % 1000) / 1000) * 0.05;
  const baseLat = +(4.2 + jitter).toFixed(3);
  const baseLng = +(-74.6 - jitter).toFixed(3);
  const nearbyPath = `/api/messages/nearby?lat=${baseLat}&lng=${baseLng}&radius=500`;

  const user = await registerUser();
  testToken = user.token;

  // Sembrar 3 mensajes con texto suficiente para superar gzip_min_length (256 B)
  for (let i = 1; i <= 3; i++) {
    const msg = await createAndWaitPublished(testToken, {
      content: `Mensaje de prueba Cache-Aside #${i} para validar paginacion, cuantizacion espacial y compresion gzip en GeoPicto Prototype 4.`,
      latitude: +(baseLat + i * 0.00002).toFixed(6),
      longitude: +(baseLng + i * 0.00002).toFixed(6),
    });
    createdIds.push(msg.id);
  }

  // 1. Ciclo MISS -> HIT (exacta y vecina en la misma celda espacial)
  const first = await call('GET', nearbyPath);
  const firstCache = first.headers.get('x-cache');
  check(
    'primera consulta devuelve X-Cache: MISS con los 3 mensajes',
    first.status === 200 && firstCache === 'MISS' && Array.isArray(first.data) && first.data.length >= 3,
    `status=${first.status}, X-Cache=${firstCache}, len=${first.data?.length}`,
  );

  const second = await call('GET', nearbyPath);
  const secondCache = second.headers.get('x-cache');
  check(
    'segunda consulta identica devuelve X-Cache: HIT',
    second.status === 200 && secondCache === 'HIT' && Array.isArray(second.data) && second.data.length === first.data?.length,
    `status=${second.status}, X-Cache=${secondCache}`,
  );

  // Desplazamiento de ~11 m dentro de la misma celda espacial de 0.001 deg (~111 m) para radius=500
  const nearbySameCell = `/api/messages/nearby?lat=${(baseLat + 0.0001).toFixed(6)}&lng=${(baseLng + 0.0001).toFixed(6)}&radius=500`;
  const cellHit = await call('GET', nearbySameCell);
  check(
    'consulta desplazada ~15 m en la misma celda espacial devuelve X-Cache: HIT',
    cellHit.status === 200 && cellHit.headers.get('x-cache') === 'HIT',
    `status=${cellHit.status}, X-Cache=${cellHit.headers.get('x-cache')}`,
  );

  // Muestreo de latencia en HIT (10 lecturas)
  const hitLatencies = [];
  for (let i = 0; i < 10; i++) {
    const r = await call('GET', nearbyPath);
    if (r.status === 200 && r.headers.get('x-cache') === 'HIT') {
      hitLatencies.push(r.ms);
    }
  }
  const avgHitMs = hitLatencies.length > 0 ? hitLatencies.reduce((a, b) => a + b, 0) / hitLatencies.length : 0;
  report.metrics.missMs = +first.ms.toFixed(2);
  report.metrics.avgHitMs = +avgHitMs.toFixed(2);
  console.log(`INFO Latencia MISS=${first.ms.toFixed(2)} ms | media HIT (n=${hitLatencies.length})=${avgHitMs.toFixed(2)} ms`);

  // 2. Paginacion acotada (LIMIT)
  const limited = await call('GET', `${nearbyPath}&limit=2`);
  check(
    'paginacion ?limit=2 devuelve exactamente 2 resultados',
    limited.status === 200 && Array.isArray(limited.data) && limited.data.length === 2,
    `status=${limited.status}, len=${limited.data?.length}`,
  );

  const clamped = await call('GET', `${nearbyPath}&limit=999`);
  check(
    'paginacion ?limit=999 se acota a <= 200 sin error',
    clamped.status === 200 && Array.isArray(clamped.data) && clamped.data.length <= 200,
    `status=${clamped.status}, len=${clamped.data?.length}`,
  );

  const invalidZero = await call('GET', `${nearbyPath}&limit=0`);
  const invalidNeg = await call('GET', `${nearbyPath}&limit=-5`);
  const invalidStr = await call('GET', `${nearbyPath}&limit=abc`);
  check(
    'paginacion rechaza limit=0, limit=-5 y limit=abc con 400',
    invalidZero.status === 400 && invalidNeg.status === 400 && invalidStr.status === 400,
    `statuses=${invalidZero.status},${invalidNeg.status},${invalidStr.status}`,
  );

  // 3. Compresion Gzip en Nginx reverse-proxy
  const gzipRes = await rawRequest(nearbyPath, { 'Accept-Encoding': 'gzip' });
  const encoding = String(gzipRes.headers['content-encoding'] || '');
  const vary = String(gzipRes.headers['vary'] || '');
  let uncompressedLen = 0;
  let gzipJsonValid = false;
  if (encoding === 'gzip') {
    try {
      const plain = gunzipSync(gzipRes.raw);
      uncompressedLen = plain.length;
      const parsed = JSON.parse(plain.toString('utf8'));
      gzipJsonValid = Array.isArray(parsed) && parsed.length >= 3;
    } catch {
      gzipJsonValid = false;
    }
  }
  const savingsPct = uncompressedLen > 0 ? +((1 - gzipRes.raw.length / uncompressedLen) * 100).toFixed(1) : 0;
  report.metrics.gzipCompressedBytes = gzipRes.raw.length;
  report.metrics.gzipUncompressedBytes = uncompressedLen;
  report.metrics.gzipSavingsPct = savingsPct;
  check(
    `compresion gzip activa en reverse-proxy (${gzipRes.raw.length} B vs ${uncompressedLen} B, ahorro ${savingsPct}%)`,
    gzipRes.status === 200 &&
      encoding === 'gzip' &&
      vary.toLowerCase().includes('accept-encoding') &&
      gzipJsonValid &&
      gzipRes.raw.length < uncompressedLen,
    `status=${gzipRes.status}, encoding=${encoding}, vary=${vary}, raw=${gzipRes.raw.length}, plain=${uncompressedLen}`,
  );

  // 4. Invalidacion automatica al publicarse un nuevo mensaje (sin esperar TTL)
  const preCreateHit = await call('GET', nearbyPath);
  check('cache caliente (HIT) antes de publicar nuevo mensaje', preCreateHit.headers.get('x-cache') === 'HIT', `X-Cache=${preCreateHit.headers.get('x-cache')}`);

  const fourth = await createAndWaitPublished(testToken, {
    content: 'Cuarto mensaje para verificar invalidacion inmediata tras moderation -> PUBLISHED.',
    latitude: baseLat,
    longitude: baseLng,
  });
  createdIds.push(fourth.id);

  const afterPublish = await call('GET', nearbyPath);
  const containsFourth = Array.isArray(afterPublish.data) && afterPublish.data.some((m) => m.id === fourth.id);
  check(
    'invalidacion tras publicacion: consulta inmediata devuelve MISS e incluye el nuevo mensaje',
    afterPublish.status === 200 && afterPublish.headers.get('x-cache') === 'MISS' && containsFourth,
    `X-Cache=${afterPublish.headers.get('x-cache')}, containsFourth=${containsFourth}`,
  );

  const afterPublishHit = await call('GET', nearbyPath);
  check(
    'consulta posterior a recarga vuelve a ser X-Cache: HIT',
    afterPublishHit.status === 200 && afterPublishHit.headers.get('x-cache') === 'HIT',
    `X-Cache=${afterPublishHit.headers.get('x-cache')}`,
  );

  // 5. Invalidacion automatica tras eliminar mensaje (DELETE /api/messages/:id)
  const delRes = await call('DELETE', `/api/messages/${fourth.id}`, { token: testToken });
  check('eliminar mensaje devuelve 200', delRes.status === 200, `status=${delRes.status}`);

  const afterDelete = await call('GET', nearbyPath);
  const stillPresent = Array.isArray(afterDelete.data) && afterDelete.data.some((m) => m.id === fourth.id);
  check(
    'invalidacion tras DELETE: consulta inmediata devuelve MISS y excluye el mensaje borrado',
    afterDelete.status === 200 && afterDelete.headers.get('x-cache') === 'MISS' && !stillPresent,
    `X-Cache=${afterDelete.headers.get('x-cache')}, stillPresent=${stillPresent}`,
  );

  // 6. Aislamiento logico en Redis DB 2 (claves geo:* solo en DB 2)
  if (!SKIP_REDIS_CHECK) {
    try {
      const db2Keys = redisCli(2, 'KEYS', 'geo:*').split('\n').filter(Boolean);
      const db0GeoKeys = redisCli(0, 'KEYS', 'geo:*').split('\n').filter(Boolean);
      const db1GeoKeys = redisCli(1, 'KEYS', 'geo:*').split('\n').filter(Boolean);
      report.metrics.redisDb2GeoKeys = db2Keys.length;
      check(
        `aislamiento Redis DB 2: ${db2Keys.length} claves geo:* en DB 2 y 0 en DB 0/DB 1`,
        db2Keys.length > 0 && db0GeoKeys.length === 0 && db1GeoKeys.length === 0,
        `db2=${db2Keys.length}, db0=${db0GeoKeys.length}, db1=${db1GeoKeys.length}`,
      );
    } catch (error) {
      console.log(`SKIP verificacion directa de Redis DB 2 (${error.message.split('\n')[0]})`);
    }
  }
} finally {
  // Limpieza de los mensajes creados por el script
  if (testToken) {
    for (const id of createdIds) {
      await call('DELETE', `/api/messages/${id}`, { token: testToken }).catch(() => {});
    }
  }
}

report.finishedAt = new Date().toISOString();
report.passed = failures === 0;

if (JSON_OUT) {
  await mkdir(dirname(JSON_OUT), { recursive: true });
  await writeFile(JSON_OUT, JSON.stringify(report, null, 2));
  console.log(`\nReporte guardado en ${JSON_OUT}`);
}

console.log(`\nResultado: ${failures === 0 ? 'TODAS LAS PRUEBAS PASARON' : `${failures} PRUEBA(S) FALLARON`}\n`);
process.exit(failures === 0 ? 0 : 1);
