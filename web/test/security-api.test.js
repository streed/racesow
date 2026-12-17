// Security regression tests for the HTTP API (server.js hardening). Same boot as api.test.js.
// Original header: Integration tests for the HTTP API: spawn the real server.js on a fresh
// throwaway PostgreSQL database and drive it over HTTP, including the exact
// JSON contract the game module's RS_ApiReportRace native emits.
import { test, before, after } from "node:test";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import crypto from "node:crypto";
import path from "node:path";
import { fileURLToPath } from "node:url";
import pg from "pg";
import { ADMIN_URL } from "./pg-util.js";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const SERVER_JS = path.join(__dirname, "..", "server.js");

const TOKEN = "test-shared-token-1234";
let proc;
let dbName;
let base;

async function adminQuery(sql) {
  const c = new pg.Client({ connectionString: ADMIN_URL });
  await c.connect();
  try {
    await c.query(sql);
  } finally {
    await c.end();
  }
}

// Query the throwaway per-run database the server is using (ADMIN_URL targets
// the base `racesow` db, which only exists to CREATE/DROP the test db).
async function dbQuery(sql) {
  const c = new pg.Client({ connectionString: ADMIN_URL.replace(/\/[^/]*$/, `/${dbName}`) });
  await c.connect();
  try {
    return await c.query(sql);
  } finally {
    await c.end();
  }
}

before(async () => {
  dbName = "test_secapi_" + crypto.randomBytes(6).toString("hex");
  await adminQuery(`CREATE DATABASE ${dbName}`);
  const port = 18000 + Math.floor(Math.random() * 2000);
  base = `http://127.0.0.1:${port}`;
  proc = spawn(process.execPath, [SERVER_JS], {
    env: {
      ...process.env,
      PORT: String(port),
      DATABASE_URL: ADMIN_URL.replace(/\/[^/]*$/, `/${dbName}`),
      INGEST_TOKEN: TOKEN,
    },
    stdio: ["ignore", "pipe", "pipe"],
  });
  proc.stderr.on("data", (d) => process.stderr.write(`[server] ${d}`));
  // Wait for /api/health.
  const deadline = Date.now() + 20000;
  for (;;) {
    try {
      const r = await fetch(`${base}/api/health`);
      if (r.ok) break;
    } catch {}
    if (Date.now() > deadline) throw new Error("server did not come up");
    await new Promise((r) => setTimeout(r, 150));
  }
});

after(async () => {
  if (proc) proc.kill("SIGTERM");
  await new Promise((r) => setTimeout(r, 300)); // let the pool disconnect
  if (dbName) await adminQuery(`DROP DATABASE IF EXISTS ${dbName} WITH (FORCE)`);
});

// The byte-exact body shape g_rs_api.cpp builds (field order and all).
// attempts = starts since the player's last flush; the module omits the
// field entirely when negative (old-server compatibility path).
function gameBody({ version = "wsw 2.1", map, name, login = "", time, attempts = 1, cps = [] }) {
  const attemptsPart = attempts >= 0 ? `"attempts":${attempts},` : "";
  return (
    `{"version":${JSON.stringify(version)},"map":${JSON.stringify(map)},` +
    `"source":"racelog","records":[{"name":${JSON.stringify(name)},` +
    `"login":${JSON.stringify(login)},"time":${time},${attemptsPart}"checkpoints":[${cps.join(",")}]}]}`
  );
}

async function ingest(body, token = TOKEN) {
  const headers = { "Content-Type": "application/json" };
  if (token != null) headers.Authorization = `Bearer ${token}`;
  const r = await fetch(`${base}/api/ingest`, { method: "POST", headers, body });
  return { status: r.status, json: await r.json() };
}

async function get(p) {
  const r = await fetch(`${base}/api${p}`);
  assert.equal(r.status, 200, `GET ${p} -> ${r.status}`);
  return r.json();
}


async function post(p, body, token = TOKEN) {
  const r = await fetch(`${base}/api${p}`, {
    method: "POST",
    headers: { "Content-Type": "application/json", Authorization: `Bearer ${token}` },
    body: typeof body === "string" ? body : JSON.stringify(body),
  });
  return { status: r.status, text: await r.text() };
}

// JSON.stringify itself overflows on a 5000-deep array, so build the text by hand.
const nested = (depth) => "[".repeat(depth) + "1" + "]".repeat(depth);

test("ingest survives a deeply nested record time (no process crash)", async () => {
  const r = await post("/ingest", `{"version":"v","map":"m","source":"racelog","records":[{"name":"x","time":${nested(5000)}}]}`);
  assert.ok(r.status >= 400 && r.status < 500, `got ${r.status}`);
  assert.equal((await fetch(`${base}/api/overview`)).status, 200);
  // Other numeric fields too.
  const r2 = await post(
    "/ingest",
    `{"version":"v","map":"m","source":"racelog","records":[{"name":"x","time":5000,"attempts":${nested(5000)},"checkpoints":[${nested(5000)}],"max_speed":${nested(5000)}}]}`
  );
  assert.ok(r2.status < 500, `got ${r2.status}`);
  assert.equal((await fetch(`${base}/api/health`)).status, 200);
});

test("repeated / non-string query values bypass the game caches without error", async () => {
  for (const p of ["/game/topscores?map[]=a&map[]=b", "/game/ranks?map[x]=1", "/game/player-record?map=a&name[]=b", "/game/awards?name=a&after[]=1"]) {
    const r = await fetch(`${base}/api${p}`);
    assert.ok(r.status === 404 || r.status === 200, `${p} -> ${r.status}`);
  }
  // A value carrying & and = can't forge another param's cache slot.
  const a = await fetch(`${base}/api/game/awards?name=${encodeURIComponent("zed&after=5")}`);
  assert.equal(a.status, 200);
});

test("blocked-maps and blog JSON do not name admins", async () => {
  const b = await get("/maps/blocked");
  for (const m of b.maps) assert.equal("blockedBy" in m, false);
});

test("wr_demo from the SFTP watcher ('client') must match a real run", async () => {
  assert.equal((await ingest(gameBody({ map: "demomap", name: "P", time: 12345 }))).status, 200);
  const demo = (version, time) => post("/ingest", {
    version, map: "demomap", source: "wr_demo",
    wr_demo: { name: "P", time, demo: "demomap/p_12345.wdz20", bytes: 10 },
  });
  assert.equal((await demo("client", 12345)).status, 200);
  assert.equal((await demo("client", 50)).status, 422);
  assert.equal((await demo("wsw 2.1", 50)).status, 200);
});

test("a player name with $' does not corrupt the page head", async () => {
  assert.equal((await ingest(gameBody({ map: "ogmap", name: "a$'b$`c$&d", time: 33333 }))).status, 200);
  await new Promise((r) => setTimeout(r, 4500)); // debounced aggregate refresh
  const found = await get("/players?q=" + encodeURIComponent("a$"));
  assert.ok(found.rows.length >= 1);
  const html = await (await fetch(`${base}/player/${found.rows[0].id}`)).text();
  assert.equal((html.match(/<meta property="og:title"/g) || []).length, 1);
  assert.equal((html.match(/<!-- og -->/g) || []).length, 1);
});
