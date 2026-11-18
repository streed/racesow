// Year in review: the window arithmetic, the report builder over a hand-built
// finish log, and the snapshot store's draft/publish/lock rules.
import { test } from "node:test";
import assert from "node:assert/strict";
import { openDatabase } from "../db.js";
import { createTestDb } from "./pg-util.js";
import { yearWindow, upcomingYear, releaseAt, buildYearReview, dueYear, runYearReviewSweep } from "../year-review.js";

async function freshDb(t) {
  const { url, drop } = await createTestDb();
  const race = await openDatabase(url);
  t.after(async () => {
    await race.close();
    await drop();
  });
  return race;
}

const ts = (iso) => Math.floor(Date.parse(iso) / 1000);

test("the window runs Dec 1 -> Dec 1 UTC, half-open", () => {
  const w = yearWindow(2026);
  assert.equal(w.start, ts("2025-12-01T00:00:00Z"));
  assert.equal(w.end, ts("2026-12-01T00:00:00Z"));
  assert.equal(releaseAt(2026), w.end);
});

test("upcomingYear flips on Dec 1, not Jan 1", () => {
  assert.equal(upcomingYear(ts("2026-11-30T23:59:59Z")), 2026);
  assert.equal(upcomingYear(ts("2026-12-01T00:00:00Z")), 2027);
  assert.equal(upcomingYear(ts("2027-01-15T00:00:00Z")), 2027);
});

async function seed(race) {
  const ver = (await race.one("SELECT id FROM version LIMIT 1"))?.id
    ?? (await race.one("INSERT INTO version (name) VALUES ('t') RETURNING id")).id;
  const player = async (name) =>
    (await race.one(
      "INSERT INTO player (name, simplified, trimmed, login) VALUES ($1,$1,$1,'') RETURNING id", [name]
    )).id;
  const map = async (name) =>
    (await race.one("INSERT INTO map (name) VALUES ($1) RETURNING id", [name])).id;
  const fin = (p, m, time, at) =>
    race.pool.query(
      "INSERT INTO finish (player_id, map_id, version_id, time, created_at) VALUES ($1,$2,$3,$4,$5)",
      [p, m, ver, time, ts(at)]
    );
  const a = await player("alice"), b = await player("bob");
  const m1 = await map("coldrun"), m2 = await map("gen_x"), m3 = await map("hidden");
  await race.pool.query("INSERT INTO map_block (map_id, blocked_at) VALUES ($1, 0)", [m3]);
  await fin(a, m3, 9000, "2026-04-01T00:00:00Z"); // blocked map: must not count
  // Before the window: sets the bar on coldrun at 50000.
  await fin(a, m1, 50000, "2025-06-01T12:00:00Z");
  // In the window: bob beats it, alice beats bob, alice slower (no record).
  await fin(b, m1, 48000, "2026-01-10T20:00:00Z");
  await fin(a, m1, 47500, "2026-02-10T20:00:00Z");
  await fin(a, m1, 49000, "2026-02-11T20:00:00Z");
  // Excluded: generated map, and one on the exact end boundary.
  await fin(a, m2, 10000, "2026-03-01T00:00:00Z");
  await fin(a, m1, 40000, "2026-12-01T00:00:00Z");
  return { a, b, m1 };
}

test("the report counts only the window, and skips generated maps", async (t) => {
  const race = await freshDb(t);
  const { a, b } = await seed(race);
  const r = await buildYearReview(race, 2026, { now: ts("2026-11-18T00:00:00Z") });
  assert.equal(r.partial, true);
  assert.equal(r._errors, undefined, JSON.stringify(r._errors));
  assert.equal(r.totals.finishes, 3, "3 coldrun finishes in the window");
  assert.equal(r.totals.players, 2);
  assert.equal(r.totals.maps, 1, "gen_ map excluded");
  // alice's FIRST finish was in 2025, bob's was this year.
  assert.equal(r.totals.newPlayers, 1);
  assert.equal(r.totals.returningPlayers, 1);
  assert.equal(r.topMaps[0].name, "coldrun");
  assert.equal(r.topPlayers[0].id, Number(a));
  assert.equal(r.records.set, 2, "bob's 48000 and alice's 47500");
  assert.equal(r.records.biggestMargin.gapMs, 2000); // 50000 -> 48000
  assert.equal(r.records.closestCall.gapMs, 500); // 48000 -> 47500
  assert.equal(r.records.holders.length, 2);
  assert.ok(b);
});

test("a published year is frozen; a draft can be regenerated", async (t) => {
  const race = await freshDb(t);
  const w = yearWindow(2026);
  assert.equal(await race.yearReviewStore(2026, w, { v: 1 }), "stored");
  assert.equal(await race.yearReviewPublic(2026), null, "drafts are not public");
  assert.equal(await race.yearReviewStore(2026, w, { v: 2 }), "stored", "draft regenerates");
  assert.deepEqual((await race.yearReviewAdmin(2026)).payload, { v: 2 });

  assert.equal(await race.yearReviewSetPublished(2026, true, 1000), true);
  assert.equal((await race.yearReviewPublic(2026)).publishedAt, 1000);
  assert.equal(await race.yearReviewStore(2026, w, { v: 3 }), "published-locked");
  assert.deepEqual((await race.yearReviewPublic(2026)).payload, { v: 2 });
  // Re-publishing keeps the original date.
  await race.yearReviewSetPublished(2026, true, 2000);
  assert.equal((await race.yearReviewPublic(2026)).publishedAt, 1000);

  await race.yearReviewSetPublished(2026, false);
  assert.equal(await race.yearReviewPublic(2026), null);
  assert.equal((await race.yearReviewList({ drafts: false })).length, 0);
  assert.equal((await race.yearReviewList({ drafts: true })).length, 1);
});

test("the Dec 1 sweep publishes once, and respects an admin's hold", async (t) => {
  const race = await freshDb(t);
  await seed(race);
  const before = ts("2026-11-30T23:59:59Z");
  const at = ts("2026-12-01T00:05:00Z");
  assert.equal(dueYear(before), 2025);
  assert.equal(dueYear(at), 2026);

  // 2025 is "due" before Dec 2026 but its Dec 1 passed long ago: it publishes too.
  assert.equal((await runYearReviewSweep(race, before)).year, 2025);

  // A stale pre-release draft is rebuilt with final numbers and published.
  await race.yearReviewStore(2026, yearWindow(2026), { stale: true }, ts("2026-11-18T00:00:00Z"));
  const r1 = await runYearReviewSweep(race, at);
  assert.deepEqual([r1.action, r1.year], ["published", 2026]);
  const pub = await race.yearReviewPublic(2026);
  assert.equal(pub.payload.totals.finishes, 3);
  assert.equal(pub.payload.partial, false);
  assert.equal(pub.publishedAt, at);

  // Second run: nothing to do.
  assert.equal((await runYearReviewSweep(race, at + 300)).action, "already-published");

  // Admin unpublishes AFTER the window closed -> the sweep must not undo it.
  await race.yearReviewSetPublished(2026, false);
  await race.pool.query("UPDATE year_review SET generated_at = $1 WHERE year = 2026", [at + 600]);
  assert.equal((await runYearReviewSweep(race, at + 900)).action, "held-by-admin");
  assert.equal(await race.yearReviewPublic(2026), null);
});
