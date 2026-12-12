#!/usr/bin/env node
// Prueba del escenario de interoperabilidad (Prototype 4, Persona 7) contra el
// sistema levantado con `docker compose up`, entrando por el perimetro HTTPS:
//
//   reverse-proxy (:443) -> api-gateway (JwtAuth + RateLimit) -> messages
//
// Verifica la medida de respuesta del escenario (docs/interop-contract.md):
//   1. Salida: GET /api/messages/nearby en GeoJSON (RFC 7946) por
//      ?format=geojson y por Accept: application/geo+json. El 100 % de las
//      respuestas debe validar contra RFC 7946.
//   2. Entrada: POST /api/interop/events con CloudEvents v1.0 + GeoJSON
//      Feature. El 100 % de los eventos validos debe aceptarse (202) en
//      < 200 ms, entrar a moderacion y publicarse.
//   3. Rechazo: el 100 % de los payloads malformados recibe 400/422 (415 si
//      el Content-Type no es JSON) sin crear mensajes en messages-db.
//
// Uso:
//   node scripts/test-interoperability.mjs [--url https://localhost] [--insecure]
//   NODE_EXTRA_CA_CERTS=nginx/certs/ca.pem node scripts/test-interoperability.mjs
//
// Opciones:
//   --max-ingest-ms <n>   umbral de aceptacion por evento (por defecto 200)
//   --events <n>          eventos validos a enviar (por defecto 5)
//
// Termina con codigo 1 si alguna verificacion falla.

import { randomUUID } from 'node:crypto';

const args = process.argv.slice(2);
const option = (name, fallback) => {
  const index = args.indexOf(name);
  return index >= 0 ? args[index + 1] : fallback;
};

if (args.includes('--insecure') || args.includes('-k')) {
  process.env.NODE_TLS_REJECT_UNAUTHORIZED = '0';
}

const BASE = option('--url', process.env.PUBLIC_URL || 'https://localhost').replace(/\/$/, '');
const MAX_INGEST_MS = Number(option('--max-ingest-ms', 200));
const VALID_EVENTS = Number(option('--events', 5));
const EVENT_TYPE = 'co.geopicto.interop.message.v1';
const RUN_ID = Date.now().toString(36);

let failures = 0;
let checks = 0;

function check(name, condition, detail = '') {
  checks += 1;
  console.log(`${condition ? 'OK  ' : 'FAIL'} ${name}${!condition && detail ? ` -> ${detail}` : ''}`);
  if (!condition) failures += 1;
  return condition;
}

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

async function call(method, path, { token, body, rawBody, headers = {} } = {}) {
  const started = performance.now();
  const response = await fetch(`${BASE}${path}`, {
    method,
    headers: {
      ...(body !== undefined ? { 'Content-Type': 'application/json' } : {}),
      ...(token ? { Authorization: `Bearer ${token}` } : {}),
      ...headers,
    },
    body: rawBody ?? (body !== undefined ? JSON.stringify(body) : undefined),
  });
  const text = await response.text();
  const elapsedMs = performance.now() - started;
  let data = null;
  try {
    data = text ? JSON.parse(text) : null;
  } catch {
    data = text;
  }
  return { status: response.status, data, headers: response.headers, elapsedMs };
}

// --- Validador RFC 7946 (subconjunto que GeoPicto produce y consume) -------

const isNumber = (value) => typeof value === 'number' && Number.isFinite(value);

function validatePosition(position, path, errors) {
  if (!Array.isArray(position) || position.length < 2 || position.length > 3 || !position.every(isNumber)) {
    errors.push(`${path} debe ser [longitude, latitude(, altitude)] numerico (RFC 7946 §3.1.1)`);
    return;
  }
  const [lng, lat] = position;
  if (lng < -180 || lng > 180) errors.push(`${path}[0] (longitud) fuera de [-180, 180]: ${lng}`);
  if (lat < -90 || lat > 90) errors.push(`${path}[1] (latitud) fuera de [-90, 90]: ${lat}`);
}

function validateFeature(feature, path, errors) {
  if (!feature || typeof feature !== 'object' || Array.isArray(feature)) {
    errors.push(`${path} debe ser un objeto Feature`);
    return;
  }
  if (feature.type !== 'Feature') errors.push(`${path}.type debe ser "Feature"`);
  if ('id' in feature && typeof feature.id !== 'string' && !isNumber(feature.id)) {
    errors.push(`${path}.id debe ser string o numero (RFC 7946 §3.2)`);
  }
  if (!('geometry' in feature)) errors.push(`${path}.geometry es obligatorio`);
  else if (feature.geometry !== null) {
    if (feature.geometry?.type !== 'Point') errors.push(`${path}.geometry.type debe ser "Point"`);
    validatePosition(feature.geometry?.coordinates, `${path}.geometry.coordinates`, errors);
  }
  if (!('properties' in feature)) errors.push(`${path}.properties es obligatorio`);
  else if (feature.properties !== null && (typeof feature.properties !== 'object' || Array.isArray(feature.properties))) {
    errors.push(`${path}.properties debe ser objeto o null`);
  }
}

function validateFeatureCollection(document) {
  const errors = [];
  if (!document || typeof document !== 'object' || Array.isArray(document)) {
    return ['la respuesta no es un objeto GeoJSON'];
  }
  if (document.type !== 'FeatureCollection') errors.push('type debe ser "FeatureCollection"');
  if ('crs' in document) errors.push('RFC 7946 elimino el miembro "crs"');
  if (!Array.isArray(document.features)) errors.push('features debe ser un arreglo');
  else document.features.forEach((feature, index) => validateFeature(feature, `features[${index}]`, errors));
  return errors;
}

// --- Datos de prueba -----------------------------------------------------

// Celda "canario" aleatoria en el Pacifico Sur, lejos de los datos sembrados:
// solo deberian aparecer en ella los eventos validos de esta corrida.
const canary = {
  latitude: Number((-55 + Math.random() * 5).toFixed(6)),
  longitude: Number((-145 + Math.random() * 5).toFixed(6)),
};
const SOURCE = `urn:geopicto:test:interop:${RUN_ID}`;

function cloudEvent(overrides = {}, { content, coordinates } = {}) {
  return {
    specversion: '1.0',
    id: randomUUID(),
    source: SOURCE,
    type: EVENT_TYPE,
    time: new Date().toISOString(),
    datacontenttype: 'application/geo+json',
    subject: 'interop-test',
    data: {
      type: 'Feature',
      geometry: { type: 'Point', coordinates: coordinates ?? [canary.longitude, canary.latitude] },
      properties: { content: content ?? `Evento externo de prueba ${RUN_ID}` },
    },
    ...overrides,
  };
}

const ceHeaders = { 'Content-Type': 'application/cloudevents+json' };

function postEvent(token, event, headers = ceHeaders) {
  return call('POST', '/api/interop/events', {
    token,
    rawBody: typeof event === 'string' ? event : JSON.stringify(event),
    headers,
  });
}

async function canaryCollection() {
  return call(
    'GET',
    `/api/messages/nearby?lat=${canary.latitude}&lng=${canary.longitude}&radius=2000&limit=200&format=geojson`
  );
}

function percentile(values, p) {
  const sorted = [...values].sort((a, b) => a - b);
  return sorted[Math.min(sorted.length - 1, Math.ceil((p / 100) * sorted.length) - 1)];
}

// --- Prueba ----------------------------------------------------------------

async function main() {
  console.log(`Perimetro: ${BASE}  Corrida: ${RUN_ID}  Celda canario: ${canary.latitude}, ${canary.longitude}\n`);

  const name = `interop${RUN_ID}`;
  const registered = await call('POST', '/api/auth/register', {
    body: { username: name, email: `${name}@geopicto.org`, password: 'secreto123' },
  });
  if (!check('registro del integrador externo', registered.status === 201 && !!registered.data?.data?.token,
    `status ${registered.status} ${JSON.stringify(registered.data)}`)) {
    throw new Error('No se pudo registrar el usuario de prueba');
  }
  const token = registered.data.data.token;
  const userId = registered.data.data.user.id;

  // --- 1. Compatibilidad: la API JSON propietaria no cambia ----------------
  console.log('\n[1] Compatibilidad del formato JSON existente');
  const legacy = await call('GET', '/api/messages/nearby?lat=4.6371&lng=-74.0834&radius=500&limit=5');
  check('nearby sin negociar sigue respondiendo JSON (arreglo)',
    legacy.status === 200 && Array.isArray(legacy.data) &&
      (legacy.headers.get('content-type') ?? '').startsWith('application/json'),
    `status ${legacy.status} ${legacy.headers.get('content-type')}`);

  // --- 2. Ingesta CloudEvents v1.0 + GeoJSON Feature -----------------------
  console.log('\n[2] Rechazo controlado de payloads invalidos');
  const invalidCases = [
    ['JSON truncado', '{"specversion":"1.0",', [400]],
    ['cuerpo vacio', '', [400]],
    ['arreglo (modo batch)', JSON.stringify([cloudEvent()]), [400]],
    ['sin specversion', cloudEvent({ specversion: undefined }), [422]],
    ['specversion 0.3', cloudEvent({ specversion: '0.3' }), [422]],
    ['sin id', cloudEvent({ id: undefined }), [422]],
    ['sin source', cloudEvent({ source: undefined }), [422]],
    ['type desconocido', cloudEvent({ type: 'com.example.unknown' }), [422]],
    ['time no RFC 3339', cloudEvent({ time: '12/12/2026 10:00' }), [422]],
    ['extension con mayusculas', cloudEvent({ PartnerRef: 'x' }), [422]],
    ['data_base64', cloudEvent({ data: undefined, data_base64: 'e30=' }), [422]],
    ['data no es Feature', cloudEvent({ data: { type: 'FeatureCollection', features: [] } }), [422]],
    ['geometria Polygon', cloudEvent({}, {}), [422], (e) => { e.data.geometry = { type: 'Polygon', coordinates: [] }; }],
    ['latitud fuera de rango', cloudEvent({}, { coordinates: [canary.longitude, 95] }), [422]],
    ['coordenadas [lat, lng] invertidas', cloudEvent({}, { coordinates: [canary.latitude, -174.5] }), [422]],
    ['content vacio', cloudEvent({}, { content: '   ' }), [422]],
  ];

  for (const [label, payload, expected, mutate] of invalidCases) {
    let event = payload;
    if (typeof event !== 'string') {
      event = JSON.parse(JSON.stringify(event));
      if (mutate) mutate(event);
    }
    const res = await postEvent(token, event);
    const isProblem = (res.headers.get('content-type') ?? '').startsWith('application/problem+json');
    check(`${label} -> ${expected.join('/')} (problem+json)`, expected.includes(res.status) && isProblem,
      `status ${res.status} ${JSON.stringify(res.data)}`);
  }

  const wrongType = await postEvent(token, cloudEvent(), { 'Content-Type': 'text/plain' });
  check('Content-Type text/plain -> 415', wrongType.status === 415, `status ${wrongType.status}`);

  const anonymous = await call('POST', '/api/interop/events', { rawBody: JSON.stringify(cloudEvent()), headers: ceHeaders });
  check('sin JWT -> 401 en el gateway', anonymous.status === 401, `status ${anonymous.status}`);

  console.log(`\n[3] Ingesta de ${VALID_EVENTS} eventos validos (umbral ${MAX_INGEST_MS} ms)`);
  const accepted = [];
  const latencies = [];
  let firstEvent = null;
  for (let i = 0; i < VALID_EVENTS; i += 1) {
    const event = cloudEvent({}, { content: `Evento externo de prueba ${RUN_ID} #${i + 1}` });
    firstEvent ??= event;
    const res = await postEvent(token, event);
    latencies.push(res.elapsedMs);
    const ok = res.status === 202 && res.data?.messageId && res.data?.status === 'PENDING' &&
      res.data?.eventId === event.id && res.headers.get('location') === `/api/messages/${res.data?.messageId}`;
    check(`evento #${i + 1} aceptado (202, PENDING) en ${res.elapsedMs.toFixed(1)} ms`, ok,
      `status ${res.status} ${JSON.stringify(res.data)}`);
    if (ok) accepted.push({ event, messageId: res.data.messageId });
  }
  const p95 = percentile(latencies, 95);
  const max = Math.max(...latencies);
  check(`100 % de los eventos validos aceptados en < ${MAX_INGEST_MS} ms (p95 ${p95.toFixed(1)} ms, max ${max.toFixed(1)} ms)`,
    accepted.length === VALID_EVENTS && max < MAX_INGEST_MS);

  const duplicate = await postEvent(token, firstEvent);
  check('reenvio del mismo evento (source + id) no duplica: 200 duplicate=true',
    duplicate.status === 200 && duplicate.data?.duplicate === true && duplicate.data?.messageId === accepted[0]?.messageId,
    `status ${duplicate.status} ${JSON.stringify(duplicate.data)}`);

  // --- 3. Moderacion: los eventos entran al flujo asincrono normal ---------
  console.log('\n[4] Flujo asincrono: message.submitted.v1 -> moderacion -> publicacion');
  if (accepted[0]) {
    let message;
    const startedAt = performance.now();
    for (let attempt = 0; attempt < 30; attempt += 1) {
      message = await call('GET', `/api/messages/${accepted[0].messageId}`, { token });
      if (message.status === 200 && message.data?.status !== 'PENDING') break;
      await sleep(500);
    }
    check(`el evento salio de moderacion y se publico (${((performance.now() - startedAt) / 1000).toFixed(1)} s)`,
      message?.status === 200 && message.data?.status === 'PUBLISHED' && message.data?.sender_id === userId,
      `status ${message?.status} ${JSON.stringify(message?.data)}`);
  }

  // --- 4. Exportacion GeoJSON RFC 7946 -------------------------------------
  console.log('\n[5] Exportacion GeoJSON (RFC 7946)');
  let collection;
  const expectedIds = new Set(accepted.map((item) => item.messageId));
  for (let attempt = 0; attempt < 30; attempt += 1) {
    collection = await canaryCollection();
    const ids = new Set((collection.data?.features ?? []).map((feature) => feature.id));
    if ([...expectedIds].every((id) => ids.has(id))) break;
    await sleep(1000);
  }

  check('?format=geojson -> 200 application/geo+json',
    collection.status === 200 && (collection.headers.get('content-type') ?? '').startsWith('application/geo+json'),
    `status ${collection.status} ${collection.headers.get('content-type')}`);
  const errors = validateFeatureCollection(collection.data);
  check('FeatureCollection valida contra RFC 7946', errors.length === 0, errors.slice(0, 5).join('; '));

  const features = collection.data?.features ?? [];
  const byId = new Map(features.map((feature) => [feature.id, feature]));
  const translated = accepted.every(({ event, messageId }) => {
    const feature = byId.get(messageId);
    const [lng, lat] = feature?.geometry?.coordinates ?? [];
    return feature && Math.abs(lng - canary.longitude) < 1e-6 && Math.abs(lat - canary.latitude) < 1e-6 &&
      feature.properties?.content === event.data.properties.content && feature.properties?.sender_id === userId &&
      feature.properties?.status === 'PUBLISHED';
  });
  check('los eventos ingeridos se exportan como Features [lng, lat] con sus propiedades', translated,
    JSON.stringify(features.slice(0, 2)));
  check(`integridad: en la celda canario solo estan los ${VALID_EVENTS} eventos validos (ningun payload invalido se guardo)`,
    features.length === accepted.length, `features ${features.length}, esperados ${accepted.length}`);

  const viaAccept = await call('GET',
    `/api/messages/nearby?lat=${canary.latitude}&lng=${canary.longitude}&radius=2000&limit=200`,
    { headers: { Accept: 'application/geo+json' } });
  check('Accept: application/geo+json -> FeatureCollection RFC 7946',
    viaAccept.status === 200 && (viaAccept.headers.get('content-type') ?? '').startsWith('application/geo+json') &&
      validateFeatureCollection(viaAccept.data).length === 0,
    `status ${viaAccept.status} ${viaAccept.headers.get('content-type')}`);
  check('la respuesta declara Vary: Accept (caches intermedias)',
    /\baccept\b/i.test(viaAccept.headers.get('vary') ?? ''), `Vary: ${viaAccept.headers.get('vary')}`);

  const bogota = await call('GET', '/api/messages/nearby?lat=4.6371&lng=-74.0834&radius=5000&limit=200&format=geojson');
  const bogotaErrors = validateFeatureCollection(bogota.data);
  check(`datos existentes (Bogota, ${bogota.data?.features?.length ?? 0} features) tambien validan RFC 7946`,
    bogota.status === 200 && bogotaErrors.length === 0, bogotaErrors.slice(0, 5).join('; '));

  const badFormat = await call('GET', '/api/messages/nearby?lat=4.6371&lng=-74.0834&radius=500&format=kml');
  check('?format=kml (no soportado) -> 400', badFormat.status === 400, `status ${badFormat.status}`);

  // --- Limpieza --------------------------------------------------------------
  for (const { messageId } of accepted) {
    await call('DELETE', `/api/messages/${messageId}`, { token });
  }

  console.log(`\n${checks - failures}/${checks} verificaciones OK`);
  if (failures > 0) {
    console.log(`${failures} verificacion(es) fallaron`);
    process.exit(1);
  }
}

main().catch((error) => {
  console.error(`\nERROR: ${error.message}${error.cause ? ` (${error.cause.code || error.cause.message})` : ''}`);
  process.exit(1);
});
