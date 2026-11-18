// Year in review over HTTP: the admin preview is admin-only and writes nothing,
// a draft is invisible publicly, and publishing is what opens the public page.
import { test, before, after } from "node:test";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import crypto from "node:crypto";
import path from "node:path";
import { fileURLToPath } from "node:url";
import pg from "pg";
import { ADMIN_URL } from "./pg-util.js";
import { hashPassword } from "../db.js";

const SERVER_JS = path.join(path.dirname(fileURLToPath(import.meta.url)), "..", "server.js");
const USER = "tester";
const PASS = "test-password-123";

let proc, db, dbName, base, cookie, csrf;

before(async () => {
  dbName = "test_year_" + crypto.randomBytes(6).toString("hex");
  const c = new pg.Client({ connectionString: ADMIN_URL });
  await c.connect();
  await c.query(`CREATE DATABASE ${dbName}`);
  await c.end();
  const dbUrl = ADMIN_URL.replace(/\/[^/]*$/, `/${dbName}`);
  const port = 18000 + Math.floor(Math.random() * 2000);
  base = `http://127.0.0.1:${port}`;
  proc = spawn(process.execPath, [SERVER_JS], {
    env: { ...process.env, PORT: String(port), DATABASE_URL: dbUrl, ADMIN_COOKIE_INSECURE: "1", INGEST_TOKEN: "yr-test" },
    stdio: ["ignore", "pipe", "pipe"],
  });
  proc.stderr.on("data", (d) => process.stderr.write(`[server] ${d}`));
  const deadline = Date.now() + 20000;
  for (;;) {
    try {
      if ((await fetch(`${base}/api/health`)).ok) break;
    } catch {}
    if (Date.now() > deadline) throw new Error("server did not come up");
    await new Promise((r) => setTimeout(r, 150));
  }
  db = new pg.Client({ connectionString: dbUrl });
  await db.connect();
  await db.query("INSERT INTO admin_user (username, password_hash, created_at) VALUES ($1,$2,$3)", [
    USER, hashPassword(PASS), Math.floor(Date.now() / 1000),
  ]);
  const login = await fetch(`${base}/admin/login`, {
    method: "POST",
    redirect: "manual",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ username: USER, password: PASS }),
  });
  const tok = (login.headers.getSetCookie?.() || []).map((c) => c.match(/^rs_admin=([^;]*)/)).find(Boolean)?.[1];
  assert.ok(tok, "admin login failed");
  cookie = `rs_admin=${tok}`;
  csrf = (await db.query("SELECT csrf FROM admin_session")).rows[0].csrf;
});

after(async () => {
  if (db) await db.end().catch(() => {});
  if (proc) proc.kill("SIGTERM");
  await new Promise((r) => setTimeout(r, 300));
  const c = new pg.Client({ connectionString: ADMIN_URL });
  await c.connect();
  await c.query(`DROP DATABASE IF EXISTS ${dbName} WITH (FORCE)`);
  await c.end();
});

const adminGet = (p) => fetch(`${base}${p}`, { headers: { cookie }, redirect: "manual" });
const adminPost = (p) =>
  fetch(`${base}${p}`, {
    method: "POST",
    redirect: "manual",
    headers: { cookie, "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ _csrf: csrf }),
  });

test("the preview is admin-only, renders, and stores nothing", async () => {
  const anon = await fetch(`${base}/admin/year/2026/preview`, { redirect: "manual" });
  assert.equal(anon.status, 302);
  assert.equal(anon.headers.get("location"), "/admin/login");

  const r = await adminGet("/admin/year/2026/preview");
  assert.equal(r.status, 200);
  const html = await r.text();
  assert.match(html, /2026 in review/);
  assert.match(html, /Preview\./);
  assert.equal((await db.query("SELECT COUNT(*)::int n FROM year_review")).rows[0].n, 0, "preview must not store");

  const json = await (await adminGet("/admin/year/2026/preview.json")).json();
  assert.equal(json.year, 2026);
  assert.equal(json._errors, undefined, JSON.stringify(json._errors));
});

test("draft -> invisible; publish -> public; unpublish -> gone", async () => {
  assert.equal((await adminPost("/admin/year/2026/generate")).status, 303);
  assert.equal((await fetch(`${base}/api/year/2026`)).status, 404, "draft must not be public");

  assert.equal((await adminPost("/admin/year/2026/publish")).status, 303);
  const pub = await fetch(`${base}/api/year/2026`);
  assert.equal(pub.status, 200);
  const body = await pub.json();
  assert.match(body.html, /2026 in review/);
  assert.doesNotMatch(body.html, /Preview\./, "the public copy has no preview banner");
  assert.deepEqual((await (await fetch(`${base}/api/year`)).json()).years.map((y) => y.year), [2026]);

  // Frozen: regenerating a published year is refused, not silently applied.
  const regen = await adminPost("/admin/year/2026/generate");
  assert.match(regen.headers.get("location"), /err=/);

  await adminPost("/admin/year/2026/publish");
  assert.equal((await fetch(`${base}/api/year/2026`)).status, 404);
});
