#!/usr/bin/env node
// P4 — Re-verificacion de los escenarios de seguridad S4 (Rate Limiting) y S5
// (Token Revocation Blacklist) sobre el clúster del API Gateway.
//
// En P4 el gateway corre como gateway-1 y gateway-2 detras del balanceador L7
// de Nginx. El Token Bucket y la Blacklist viven en Redis (DB 1), compartido
// por ambas replicas; si cada replica guardara su propio estado, un atacante
// tendria el doble de cuota y un token revocado seguiria valido en la otra
// replica. Este script lo comprueba:
//
//   1. Topologia -> gateway-1 y gateway-2 corriendo y sanos.
//   2. S4 global -> rafaga paralela de POST /api/messages con un mismo usuario
//                   (cuota message-write: 10). Las peticiones se reparten entre
//                   las dos replicas (access log de Nginx, upstream=) y aun asi
//                   pasan como maximo ~10 en total, no 10 por replica.
//   3. S5 global -> el token sirve en ambas replicas; tras POST /api/auth/logout
//                   una rafaga paralela con el mismo token recibe 401 en TODAS
//                   las peticiones, las atienda gateway-1 o gateway-2.
//   4. Suites    -> ejecuta scripts/test-rate-limit.mjs --mode protected y
//                   scripts/test-token-revocation.mjs --mode on contra el clúster.
//
// Uso:
//   node scripts/test-security-cluster.mjs [--gateway https://localhost] [--insecure] [--skip-suites]
//
//   Para verificar el certificado de la CA local (scripts/generate-certs.sh):
//     NODE_EXTRA_CA_CERTS=nginx/certs/ca.pem node scripts/test-security-cluster.mjs
//
// La cuota de login/registro es por IP (10/min): si se acaba de correr otra
// prueba, conviene esperar un minuto. Termina con codigo 1 si algo falla.

import { execFileSync, spawnSync } from 'node:child_process';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const args = process.argv.slice(2);
const option = (name, fallback) => {
  const index = args.indexOf(name);
  return index >= 0 ? args[index + 1] : fallback;
};
const INSECURE = args.includes('--insecure') || args.includes('-k');
if (INSECURE) process.env.NODE_TLS_REJECT_UNAUTHORIZED = '0';

const GATEWAY = option('--gateway', process.env.PUBLIC_URL || 'https://localhost').replace(/\/$/, '');
const SKIP_SUITES = args.includes('--skip-suites');
const REPLICAS = ['gateway-1', 'gateway-2'];
const RUN_ID = `sec${Date.now().toString(36)}`;
// Cuota message-write (application.yml): 10 seguidas, +20/min. Una rafaga de
// ~1 s puede recibir 1 ficha de recarga; se tolera 1 mas por margen.
const WRITE_CAPACITY = 10;
const BURST = 24;

let failures = 0;
function check(name, condition, detail = '') {
  console.log(`${condition ? 'OK  ' : 'FAIL'} ${name}${!condition && detail ? ` -> ${detail}` : ''}`);
  if (!condition) failures += 1;
  return condition;
}
const info = (text) => console.log(`INFO ${text}`);
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

function compose(...composeArgs) {
  return execFileSync('docker', ['compose', ...composeArgs], { cwd: ROOT, encoding: 'utf-8', stdio: ['ignore', 'pipe', 'pipe'] });
}

async function call(method, path, { token, body, tag } = {}) {
  const sep = path.includes('?') ? '&' : '?';
  const response = await fetch(`${GATEWAY}${path}${tag ? `${sep}sec=${RUN_ID}-${tag}` : ''}`, {
    method,
    headers: {
      ...(body ? { 'Content-Type': 'application/json' } : {}),
      ...(token ? { Authorization: `Bearer ${token}` } : {}),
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
  return { status: response.status, data };
}

// IP de cada replica en edge_net -> nombre, para leer upstream= del log de Nginx.
function replicaByIp() {
  const map = {};
  for (const replica of REPLICAS) {
    try {
      const id = compose('ps', '-q', replica).trim();
      const ips = execFileSync('docker', ['inspect', '-f', '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}', id], { encoding: 'utf-8' });
      for (const ip of ips.trim().split(/\s+/)) map[ip] = replica;
    } catch {
      // se reporta en la verificacion de topologia
    }
  }
  return map;
}

// Lineas del access log de Nginx de una rafaga: replica que atendio y status.
function served(tag) {
  const ips = replicaByIp();
  const log = compose('logs', '--no-log-prefix', '--since', '10m', 'reverse-proxy');
  return log
    .split('\n')
    .filter((line) => line.includes(`sec=${RUN_ID}-${tag}-`))
    .map((line) => {
      const status = Number(line.match(/" (\d{3}) /)?.[1]);
      // Con reintento hay "ip1:8080, ip2:8080": cuenta la ultima replica.
      const upstream = line.match(/upstream=(.+?) urt=/)?.[1].split(',').pop().trim() ?? '';
      return { status, replica: ips[upstream.split(':')[0]] ?? upstream };
    });
}

const byReplica = (entries) =>
  entries.reduce((acc, e) => {
    acc[e.replica] ??= {};
    acc[e.replica][e.status] = (acc[e.replica][e.status] ?? 0) + 1;
    return acc;
  }, {});

async function register() {
  const name = `sec${Date.now().toString(36)}`;
  const res = await call('POST', '/api/auth/register', {
    body: { username: name, email: `${name}@geopicto.org`, password: 'secreto123' },
  });
  return res.data?.data;
}

async function main() {
  console.log(`S4 / S5 en clúster — gateway: ${GATEWAY}\n`);

  // 1. Topologia
  console.log('1. Topologia');
  let ps = '';
  try {
    ps = compose('ps', '--format', '{{.Service}} {{.Health}}', ...REPLICAS);
  } catch (error) {
    ps = error.message;
  }
  for (const replica of REPLICAS) {
    check(`${replica} corriendo y sano`, new RegExp(`^${replica} healthy`, 'm').test(ps), ps.trim());
  }

  const user = await register();
  if (!check('registro de usuario de prueba', !!user?.token, 'cuota de registro agotada? espera 1 minuto')) return;
  const token = user.token;

  // 2. S4: cuota global
  console.log('\n2. S4 Rate Limiting: cuota global entre replicas');
  const here = { latitude: 4.6371, longitude: -74.0834 };
  const writes = await Promise.all(
    Array.from({ length: BURST }, (_, i) =>
      call('POST', '/api/messages', { token, tag: `s4-${i}`, body: { content: `Rafaga S4 ${RUN_ID} #${i}`, ...here } })
    )
  );
  const created = writes.filter((w) => w.status === 201);
  const limited = writes.filter((w) => w.status === 429);
  await sleep(1000);
  const s4 = byReplica(served('s4'));
  info(`rafaga de ${BURST} POST /api/messages: ${created.length} x 201, ${limited.length} x 429`);
  info(`reparto por replica: ${JSON.stringify(s4)}`);
  check('la rafaga se repartio entre las dos replicas del gateway', REPLICAS.every((r) => s4[r]), JSON.stringify(s4));
  check(`cuota global: pasaron ${created.length} escrituras (<= ${WRITE_CAPACITY + 2}), no ${WRITE_CAPACITY} por replica`,
    created.length >= 1 && created.length <= WRITE_CAPACITY + 2);
  check('el exceso recibio 429 Too Many Requests', limited.length >= BURST - WRITE_CAPACITY - 2, `${limited.length} x 429`);
  check('ambas replicas aplicaron el limite (ambas respondieron 429)', REPLICAS.every((r) => s4[r]?.[429]), JSON.stringify(s4));

  // Limpieza de los mensajes creados por la rafaga.
  for (const message of created) {
    if (message.data?.id) await call('DELETE', `/api/messages/${message.data.id}`, { token });
  }

  // 3. S5: blacklist global
  console.log('\n3. S5 Token Revocation: blacklist global entre replicas');
  const before = await Promise.all(Array.from({ length: 12 }, (_, i) => call('GET', '/api/profiles/me', { token, tag: `s5ok-${i}` })));
  await sleep(500);
  const s5ok = byReplica(served('s5ok'));
  check('antes del logout el token sirve en las dos replicas',
    before.every((r) => r.status === 200) && REPLICAS.every((r) => s5ok[r]?.[200]), JSON.stringify(s5ok));

  const logout = await call('POST', '/api/auth/logout', { token });
  check('logout', logout.status === 200, `status ${logout.status}`);

  const after = await Promise.all(Array.from({ length: 12 }, (_, i) => call('GET', '/api/profiles/me', { token, tag: `s5rev-${i}` })));
  await sleep(1000);
  const s5rev = byReplica(served('s5rev'));
  info(`tras el logout: ${JSON.stringify(s5rev)}`);
  check('tras el logout, el token revocado recibe 401 en TODAS las peticiones', after.every((r) => r.status === 401),
    [...new Set(after.map((r) => r.status))].join(','));
  check('el rechazo ocurre en las dos replicas (blacklist compartida en Redis)', REPLICAS.every((r) => s5rev[r]?.[401]), JSON.stringify(s5rev));

  // 4. Suites existentes de P3 contra el clúster
  if (SKIP_SUITES) return;
  for (const [script, mode] of [
    ['scripts/test-token-revocation.mjs', 'on'],
    ['scripts/test-rate-limit.mjs', 'protected'],
  ]) {
    console.log(`\n4. node ${script} --mode ${mode}`);
    const run = spawnSync(process.execPath, [script, '--mode', mode, '--gateway', GATEWAY, ...(INSECURE ? ['--insecure'] : [])], {
      cwd: ROOT,
      stdio: 'inherit',
      env: process.env,
    });
    check(`${script} --mode ${mode} pasa sobre el clúster`, run.status === 0, `codigo ${run.status}`);
  }
}

try {
  await main();
} catch (error) {
  console.error(`test-security-cluster: ${error.message}`);
  failures += 1;
}
console.log(failures === 0 ? '\nS4 y S5 se mantienen en el clúster del gateway.' : `\n${failures} verificacion(es) fallaron.`);
process.exit(failures === 0 ? 0 : 1);
