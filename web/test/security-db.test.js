// Security-audit regressions at the data layer: censored ghost serving (WC-3),
// bounded search text (WC-5), and cross-checked client demos (W5).
import { test } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import zlib from "node:zlib";

// GHOST_DIR is read when db.js loads, so point it at a scratch dir first.
process.env.GHOST_DIR = fs.mkdtempSync(path.join(os.tmpdir(), "ghosts-"));
const { openDatabase } = await import("../db.js");
const { createTestDb } = await import("./pg-util.js");

async function freshDb(t) {
  const { url, drop } = await createTestDb();
  const race = await openDatabase(url);
  t.after(async () => {
    await race.close();
    await drop();
  });
  return race;
}

const VER = "wsw 2.1";
const ghost = (race, name, time = 40000) =>
  race.upsertPlayerGhost({
    version: VER, map: "ghostmap", name, login: "secret-login", time, hz: 20,
    frames: [[0, 0, 0, 0, 0, 0, 0, 0, 0]], cps: [],
  });

test("ghostForServe masks the holder name, drops login, honours force-censor", async (t) => {
  const race = await freshDb(t);
  assert.equal(await ghost(race, "^1Nigger^7"), true);
  const mapId = Number((await race.one("SELECT id FROM map WHERE name = 'ghostmap'")).id);

  let gz = await race.ghostForServe(mapId);
  let g = JSON.parse(zlib.gunzipSync(gz).toString());
  assert.equal(g.player, "^1******^7");
  assert.equal("login" in g, false);
  assert.equal(g.map, "ghostmap");
  // Unchanged raw ghost still holds the raw name (history intact).
  assert.match(zlib.gunzipSync(await race.ghostGzip(mapId)).toString(), /Nigger/);
  assert.equal(await race.ghostForServe(mapId + 999), null);

  // Memo: same bytes while the censor config object is unchanged.
  assert.equal(await race.ghostForServe(mapId), gz);
});

test("per-player force-censor applies in ghostForServe and gameGhostText", async (t) => {
  const race = await freshDb(t);
  await ghost(race, "Perfectly Fine");
  const mapId = Number((await race.one("SELECT id FROM map WHERE name = 'ghostmap'")).id);
  const pid = Number((await race.one("SELECT player_id FROM player_ghost WHERE map_id = $1", [mapId])).player_id);

  let g = JSON.parse(zlib.gunzipSync(await race.ghostForServe(mapId)).toString());
  assert.equal(g.player, "Perfectly Fine");

  await race.setPlayerCensor(pid, "censor", "test", "mod");
  await race.refreshCensor();
  g = JSON.parse(zlib.gunzipSync(await race.ghostForServe(mapId)).toString());
  assert.notEqual(g.player, "Perfectly Fine", "override invalidates the memo and masks");
  assert.match(g.player, /^\**$|\*/);
  const text = await race.gameGhostText("ghostmap");
  assert.ok(!text.split("\n")[1].includes("Perfectly"), "in-game second line is masked too");
});

test("mapgenGallery masks the requester description with the word list", async (t) => {
  const race = await freshDb(t);
  const now = 1780000000;
  await race.pool.query(
    `INSERT INTO mapgen_job (token, description, status, map_name, published_at, created_at, identity, quota_day)
     VALUES ($1, $2, 'published', 'gen_x', $3, $3, decode(repeat('ab',16),'hex'), '2026-12-01')`,
    ["a".repeat(32), "a course for the Nigger crowd", now]
  );
  const gal = await race.mapgenGallery();
  assert.equal(gal.maps.length, 1);
  assert.ok(!/nigger/i.test(gal.maps[0].description));
  assert.ok(gal.maps[0].description.includes("******"));
});

test("oversized and non-string q never throw and return a normal shape", async (t) => {
  const race = await freshDb(t);
  await race.ingest({ version: VER, map: "qmap", source: "racelog", records: [{ name: "Qplayer", login: "", time: 1000, checkpoints: [] }] });
  await race.refreshAggregates();
  const big = "x".repeat(7000);
  for (const q of [big, ["a", "b"], { a: 1 }, 5]) {
    const m = await race.maps({ q });
    assert.ok(Array.isArray(m.rows), "maps rows");
    const d = await race.demoMaps({ q });
    assert.ok(d && Array.isArray(d.rows), "demoMaps rows");
    const p = await race.players({ q });
    assert.ok(Array.isArray(p.rows), "players rows");
    const s = await race.search(q);
    assert.deepEqual(Object.keys(s).sort(), ["maps", "players"]);
  }
});

test("upsertPlayerDemo requireRun: only a server-recorded (map, player, time) is accepted", async (t) => {
  const race = await freshDb(t);
  await race.ingest({ version: VER, map: "demomap", source: "racelog", records: [{ name: "Runner", login: "", time: 12345, checkpoints: [] }] });
  const base = { version: "client", map: "demomap", name: "Runner", demoPath: "x/y.wdz20", requireRun: true };

  assert.equal(await race.upsertPlayerDemo({ ...base, time: 12345 }), true);
  const row = await race.one("SELECT time FROM player_demo");
  assert.equal(Number(row.time), 12345);

  // A forged faster demo is rejected and leaves the pointer alone.
  assert.equal(await race.upsertPlayerDemo({ ...base, time: 50, demoPath: "forged.wdz20" }), false);
  assert.equal(Number((await race.one("SELECT time FROM player_demo")).time), 12345);

  // An unknown player forging a time leaves no player/map/version rows behind.
  const before = {
    p: (await race.one("SELECT count(*)::int c FROM player")).c,
    m: (await race.one("SELECT count(*)::int c FROM map")).c,
    v: (await race.one("SELECT count(*)::int c FROM version")).c,
  };
  assert.equal(await race.upsertPlayerDemo({ ...base, version: "forgedver", map: "newmap", name: "Ghosty", time: 50 }), false);
  assert.deepEqual({
    p: (await race.one("SELECT count(*)::int c FROM player")).c,
    m: (await race.one("SELECT count(*)::int c FROM map")).c,
    v: (await race.one("SELECT count(*)::int c FROM version")).c,
  }, before, "rejected forgery must roll back its id-resolution rows");

  // Server-recorded demos (requireRun false) behave as before: no cross-check.
  assert.equal(await race.upsertPlayerDemo({ ...base, requireRun: false, time: 9000, demoPath: "srv.wdz20" }), true);
  assert.equal(Number((await race.one("SELECT time FROM player_demo")).time), 9000);
});
