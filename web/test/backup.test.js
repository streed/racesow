// End-to-end tests for the public database backup (backup/backup.sh).
//
// A fresh throwaway database is seeded with race records AND every kind of
// secret the backup must NOT leak (an ingest token hash + server IP, a
// moderator account + session, a map-flag report with a reporter-IP hash).
// backup.sh then runs against it and we assert on the produced SQL:
//   * race records are present, server names are present;
//   * no token, IP, admin credential, session, CSRF, or reporter hash appears;
//   * the excluded tables are not even defined.
// Finally the dump is restored into a second empty database to prove it is
// valid and that the sensitive rows/tables really are gone after a round-trip.
//
// Skips cleanly if pg_dump/psql/zip/unzip are not on PATH (matches the sidecar's
// runtime, which ships them via the postgres:16 image).
import { test } from "node:test";
import assert from "node:assert/strict";
import path from "node:path";
import os from "node:os";
import { fileURLToPath } from "node:url";
import { mkdtemp, rm, readFile, readdir, writeFile } from "node:fs/promises";
import { execFile as execFileCb, execFileSync, spawn } from "node:child_process";
import { promisify } from "node:util";
import pg from "pg";
import { openDatabase } from "../db.js";
import { createTestDb } from "./pg-util.js";

const execFile = promisify(execFileCb);
const __dirname = path.dirname(fileURLToPath(import.meta.url));
const BACKUP_SH = path.resolve(__dirname, "../../backup/backup.sh");

function haveTools() {
  try {
    for (const t of ["pg_dump", "psql", "zip", "unzip"]) execFileSync("sh", ["-c", `command -v ${t}`]);
    return true;
  } catch {
    return false;
  }
}
const TOOLS = haveTools();

// Distinctive sentinels so grepping the dump is unambiguous.
const SECRETS = {
  token: "TOKENHASH_deadbeefdeadbeefdeadbeef",
  address: "10.11.12.13:44400",
  adminUser: "moderator_backuptest",
  pwHash: "scrypt$SALTSENTINEL$HASHSENTINEL_cafef00d",
  session: "SESSIONHASH_0badc0de0badc0de",
  csrf: "CSRFSENTINEL_feedface",
  reporter: "REPORTERHASH_8badf00d8badf00d",
  // A tournament entry code redeems a competition slot in-game, so the whole
  // entrant table stays out of the dump.
  entryCode: "ENTRYCODE_c0ffee15gooD",
  // Admin usernames that authored an achievement / tournament definition. The
  // rows themselves are public; these two columns are not.
  achievementAuthor: "admin_ach_author_sentinel",
  tournamentAuthor: "admin_trn_author_sentinel",
  // The admin who overrode a Monthly Cup skip. It lives INSIDE a JSONB blob
  // rather than its own column, which is exactly why it is easy to miss: a
  // wholesale dump of the decision table would publish it.
  monthlyForcedBy: "admin_forced_the_cup_sentinel",
  // A `blocked` Monthly Cup row has tournament_id NULL (so the draft filter lets
  // it through) but names the colliding tournaments in detail.blockedBy.
  blockedDraftName: "BLOCKEDBY_draft_name_sentinel",
  blockedDraftSlug: "blockedby-draft-slug-sentinel",
};
const PUBLIC = {
  map: "backuptest_map",
  player: "BackupTestRacer",
  login: "backuptestlogin",
  server: "BackupTest EU Node",
  time: 123456,
  achievement: "BackupTest First Blood",
  tournament: "BackupTest Winter Cup",
};

async function seed(pool) {
  const now = 1_700_000_000;
  await pool.query(`INSERT INTO version (id, name) VALUES (1, 'wsw 2.1')`);
  await pool.query(`INSERT INTO map (id, name) VALUES (1, $1)`, [PUBLIC.map]);
  await pool.query(
    `INSERT INTO player (id, name, simplified, trimmed, login) VALUES (1, $1, $1, $1, $2)`,
    [PUBLIC.player, PUBLIC.login]
  );
  await pool.query(
    `INSERT INTO server (id, name, token_hash, status, created_at, last_seen_at, records, address)
     VALUES (1, $1, $2, 'trusted', $3, $3, 1, $4)`,
    [PUBLIC.server, SECRETS.token, now, SECRETS.address]
  );
  await pool.query(
    `INSERT INTO race (id, version_id, player_id, map_id, time, version_rank, global_rank, server_id, created_at)
     VALUES (1, 1, 1, 1, $1, 1, 1, 1, $2)`,
    [PUBLIC.time, now]
  );
  await pool.query(`INSERT INTO checkpoint (race_id, number, time) VALUES (1, 1, 50000)`);
  await pool.query(
    `INSERT INTO run_tally (player_id, map_id, version_id, finishes, attempts, last_finish)
     VALUES (1, 1, 1, 1, 3, $1)`,
    [now]
  );
  // Secrets that must never appear in a public backup.
  await pool.query(
    `INSERT INTO admin_user (id, username, password_hash, created_at) VALUES (1, $1, $2, $3)`,
    [SECRETS.adminUser, SECRETS.pwHash, now]
  );
  await pool.query(
    `INSERT INTO admin_session (token_hash, admin_id, csrf, created_at, expires_at)
     VALUES ($1, 1, $2, $3, $4)`,
    [SECRETS.session, SECRETS.csrf, now, now + 3600]
  );
  await pool.query(
    `INSERT INTO map_flag (map_id, reason, reporter_hash, created_at) VALUES (1, 'broken', $1, $2)`,
    [SECRETS.reporter, now]
  );

  // Achievements + tournaments: the rows are public, but each carries the admin
  // username that authored it, and an entrant row carries a live entry code.
  await pool.query(
    `INSERT INTO achievement (slug, title, description, tier, rule, created_at, created_by, active)
     VALUES ('backuptest-first', $1, 'first finish', 'bronze', '{"kind":"finishes","min":1}'::jsonb, $2, $3, TRUE)`,
    [PUBLIC.achievement, now, SECRETS.achievementAuthor]
  );
  await pool.query(
    `INSERT INTO player_achievement (achievement_id, player_id, awarded_at)
     VALUES ((SELECT id FROM achievement WHERE slug = 'backuptest-first'), 1, $1)`,
    [now]
  );
  // Unpublished material the PUBLIC dump must not carry: a hidden+active and an
  // inactive achievement, and a draft tournament with a map pool.
  await pool.query(
    `INSERT INTO achievement (slug, title, description, tier, rule, created_at, hidden, active) VALUES
       ('backuptest-secret', 'LEAK hidden achievement', 'x', 'bronze', '{"kind":"finishes","min":1}'::jsonb, $1, TRUE, TRUE),
       ('backuptest-inactive', 'LEAK inactive achievement', 'x', 'bronze', '{"kind":"finishes","min":1}'::jsonb, $1, FALSE, FALSE)`,
    [now]
  );
  await pool.query(
    `INSERT INTO tournament (slug, name, starts_at, ends_at, created_at, status)
     VALUES ('backuptest-draft', 'LEAK draft tournament', $1::bigint + 40000000, $1::bigint + 40086400, $1::bigint, 'draft')`,
    [now]
  );
  await pool.query(
    `INSERT INTO tournament_map (tournament_id, map_id, position)
     VALUES ((SELECT id FROM tournament WHERE slug = 'backuptest-draft'), 1, 0)`
  );
  await pool.query(
    `INSERT INTO tournament (slug, name, starts_at, ends_at, created_at, created_by, status)
     VALUES ('backuptest-cup', $1, $2, $3, $2, $4, 'published')`,
    [PUBLIC.tournament, now, now + 86400, SECRETS.tournamentAuthor]
  );
  const trn = `(SELECT id FROM tournament WHERE slug = 'backuptest-cup')`;
  await pool.query(`INSERT INTO tournament_map (tournament_id, map_id) VALUES (${trn}, 1)`);
  await pool.query(
    `INSERT INTO tournament_entrant (tournament_id, code, created_at) VALUES (${trn}, $1, $2)`,
    [SECRETS.entryCode, now]
  );
  await pool.query(
    `INSERT INTO tournament_standing (tournament_id, player_id, place, points) VALUES (${trn}, 1, 1, 25)`
  );
  await pool.query(
    `INSERT INTO tournament_trophy (tournament_id, player_id, place, awarded_at) VALUES (${trn}, 1, 1, $1)`,
    [now]
  );
  // A Monthly Cup decision. The pool/reason is public record; forcedBy is not.
  await pool.query(
    `INSERT INTO tournament_auto_period (series_key, period, decision, tournament_id, detail, decided_at)
     VALUES ('monthly-cup', '2026-08', 'forced', ${trn}, $1::jsonb, $2)`,
    [JSON.stringify({ reason: "forced by an operator", forcedBy: SECRETS.monthlyForcedBy }), now]
  );
  // A blocked decision naming one draft and one published tournament, in the
  // shape db.js writes (id/slug/name/status/startsAt/endsAt).
  await pool.query(
    `INSERT INTO tournament_auto_period (series_key, period, decision, tournament_id, detail, decided_at)
     VALUES ('monthly-cup', '2026-09', 'blocked', NULL, $1::jsonb, $2)`,
    [
      JSON.stringify({
        reason: "the calendar slot is taken",
        blockedBy: [
          { id: 9001, slug: SECRETS.blockedDraftSlug, name: SECRETS.blockedDraftName, status: "draft", startsAt: now, endsAt: now + 1 },
          { id: 9002, slug: "backuptest-cup", name: PUBLIC.tournament, status: "published", startsAt: now, endsAt: now + 1 },
        ],
      }),
      now,
    ]
  );
}

// Run backup.sh against `dbUrl`, unzip into `dir`, return { sql, files, meta }.
async function runBackup(dbUrl, dir) {
  await execFile("sh", [BACKUP_SH], {
    env: { ...process.env, DATABASE_URL: dbUrl, OUT_DIR: dir, BACKUP_KEEP: "3" },
  });
  const out = path.join(dir, "extracted");
  await execFile("unzip", ["-o", "-q", path.join(dir, "racesow-db-latest.zip"), "-d", out]);
  const files = await readdir(out);
  const sqlName = files.find((f) => f.endsWith(".sql"));
  const sql = await readFile(path.join(out, sqlName), "utf8");
  const meta = JSON.parse(await readFile(path.join(dir, "racesow-db-latest.json"), "utf8"));
  return { sql, files, meta };
}

test("backup keeps race records and drops every secret", { skip: !TOOLS && "pg_dump/psql/zip/unzip not on PATH" }, async (t) => {
  const { url, drop } = await createTestDb();
  const race = await openDatabase(url);
  const dir = await mkdtemp(path.join(os.tmpdir(), "rs-backup-"));
  t.after(async () => {
    await race.close();
    await drop();
    await rm(dir, { recursive: true, force: true });
  });

  await seed(race.pool);
  const { sql, files, meta } = await runBackup(url, dir);

  // --- Public race data survives -------------------------------------------
  assert.match(sql, /CREATE EXTENSION IF NOT EXISTS pg_trgm/, "pg_trgm needed by the trigram indexes");
  assert.ok(sql.includes(PUBLIC.map), "map name present");
  assert.ok(sql.includes(PUBLIC.player), "player name present");
  assert.ok(sql.includes(PUBLIC.login), "player login present (public identity)");
  assert.ok(sql.includes(String(PUBLIC.time)), "race time present");
  assert.ok(sql.includes(PUBLIC.server), "server name present");
  assert.ok(sql.includes(PUBLIC.achievement), "achievement definition present");
  assert.ok(sql.includes(PUBLIC.tournament), "tournament present");
  assert.ok(!sql.includes("LEAK"), "hidden/inactive achievements and draft tournaments are not published");
  assert.ok(!sql.includes("backuptest-draft"), "draft tournament slug absent");
  // Server/achievement/tournament data is re-added through sanitized column lists.
  assert.match(sql, /COPY public\.server \(id, name, status, created_at, last_seen_at, records\)/);
  assert.match(sql, /COPY public\.achievement \(id, slug, title, description, tier, rule, time_window/);
  // The FULL column list, not a prefix. A prefix regex is precisely how a new
  // `tournament` column gets silently dropped from the public backup while both
  // of these tests stay green.
  assert.match(
    sql,
    /COPY public\.tournament \(id, slug, name, description, starts_at, ends_at, status, scoring, join_open, repeat_every_days, repeat_gap_days, series_key, edition, finalized_at, created_at, updated_at, created_by\)/
  );
  assert.match(
    sql,
    /COPY public\.tournament_auto_period \(series_key, period, decision, tournament_id, detail, decided_at\)/
  );

  // --- Every secret is gone -------------------------------------------------
  for (const [label, value] of Object.entries(SECRETS)) {
    assert.ok(!sql.includes(value), `secret ${label} must not appear in the backup`);
  }
  // The blocked row survives, with its non-draft blocker kept.
  assert.match(sql, /\bblocked\b[^\n]*backuptest-cup/, "blocked decision keeps its published blocker");
  // The private / moderation tables are not even defined in the dump.
  for (const tbl of [
    "admin_user",
    "admin_session",
    "map_flag",
    "map_block",
    "server_log",
    "censor_term",
    "player_censor",
    "map_censor",
    "tournament_entrant",
  ]) {
    assert.ok(!sql.includes(`CREATE TABLE public.${tbl}`), `${tbl} must not be dumped`);
  }

  // --- Archive + metadata ---------------------------------------------------
  assert.ok(files.includes("README.txt") && files.includes("manifest.json"), "archive has README + manifest");
  assert.equal(meta.download_url, "/backup/racesow-db-latest.zip");
  assert.equal(meta.row_counts.race, 1);
  assert.ok(/^[0-9a-f]{64}$/.test(meta.sha256), "sha256 recorded");
  assert.ok(meta.excluded.join(" ").toLowerCase().includes("token"), "excludes are advertised");
});

test("backup restores into an empty database with secrets absent", { skip: !TOOLS && "pg_dump/psql/zip/unzip not on PATH" }, async (t) => {
  const src = await createTestDb();
  const race = await openDatabase(src.url);
  const dest = await createTestDb(); // left empty — the dump must build it
  const dir = await mkdtemp(path.join(os.tmpdir(), "rs-backup-"));
  const client = new pg.Client({ connectionString: dest.url });
  t.after(async () => {
    await client.end().catch(() => {});
    await race.close();
    await src.drop();
    await dest.drop();
    await rm(dir, { recursive: true, force: true });
  });

  await seed(race.pool);
  const { files } = await runBackup(src.url, dir);
  const sqlName = files.find((f) => f.endsWith(".sql"));
  const sqlPath = path.join(dir, "extracted", sqlName);

  // Restore into the empty DB. No ON_ERROR_STOP: a client newer than the server
  // (dev box pg_dump 17 vs pg 16) emits a harmless unknown-GUC SET; the row/
  // table assertions below are the real proof the restore succeeded.
  await execFile("psql", [dest.url, "-q", "-f", sqlPath]);
  await client.connect();

  const n = async (sql) => Number((await client.query(sql)).rows[0].n);
  assert.equal(await n("SELECT count(*) n FROM race"), 1, "races restored");
  assert.equal(await n("SELECT count(*) n FROM checkpoint"), 1, "checkpoints restored");
  assert.equal(await n("SELECT count(*) n FROM run_tally"), 1, "tallies restored");

  // Achievements + tournaments survive the round-trip. These are the tables
  // whose sanitized parent rows must load BEFORE the foreign keys are validated
  // — if the ordering regressed, the restore above would already have failed.
  // Compared against the SOURCE rather than a literal: the migrations seed a
  // few dozen achievement definitions, and that count moves as seeds are added.
  const srcN = async (sql) => Number((await race.pool.query(sql)).rows[0].n);
  for (const tbl of [
    "achievement",
    "player_achievement",
    "tournament",
    "tournament_map",
    "tournament_standing",
    "tournament_trophy",
    "tournament_auto_period",
  ]) {
    // Only what the public site publishes round-trips: no draft tournaments, no
    // hidden/inactive achievements, and nothing hanging off them.
    const published = {
      achievement: "SELECT count(*) n FROM achievement WHERE active AND NOT hidden",
      player_achievement:
        "SELECT count(*) n FROM player_achievement pa JOIN achievement a ON a.id = pa.achievement_id WHERE a.active AND NOT a.hidden",
      tournament: "SELECT count(*) n FROM tournament WHERE status <> 'draft'",
      tournament_map:
        "SELECT count(*) n FROM tournament_map tm JOIN tournament t ON t.id = tm.tournament_id WHERE t.status <> 'draft'",
    };
    const before = await srcN(published[tbl] || `SELECT count(*) n FROM ${tbl}`);
    assert.ok(before > 0, `fixture seeded ${tbl}`);
    assert.equal(await n(`SELECT count(*) n FROM ${tbl}`), before, `${tbl} restored in full`);
  }

  // The admin usernames on those public rows are gone.
  const ach = (
    await client.query("SELECT title, created_by, updated_by FROM achievement WHERE slug = 'backuptest-first'")
  ).rows[0];
  assert.equal(ach.title, PUBLIC.achievement);
  assert.equal(ach.created_by, null, "achievement author stripped");
  const trn = (await client.query("SELECT name, created_by FROM tournament WHERE slug = 'backuptest-cup'")).rows[0];
  assert.equal(trn.name, PUBLIC.tournament);
  assert.equal(trn.created_by, null, "tournament author stripped");

  // A restored instance can still define new achievements/tournaments — the
  // identity sequences were advanced past the restored rows.
  await assert.doesNotReject(
    client.query(
      `INSERT INTO achievement (slug, title, rule, created_at)
       VALUES ('post-restore', 'Post Restore', '{}'::jsonb, 1) RETURNING id`
    ),
    "achievement identity sequence set"
  );

  // Excluded tables never came back.
  for (const tbl of [
    "admin_user",
    "admin_session",
    "map_flag",
    "map_block",
    "server_log",
    "censor_term",
    "player_censor",
    "map_censor",
    "tournament_entrant",
  ]) {
    const reg = (await client.query("SELECT to_regclass($1) AS r", [`public.${tbl}`])).rows[0].r;
    assert.equal(reg, null, `${tbl} must not exist after restore`);
  }
  // The server row is there by name, but its secrets are NULL.
  const srv = (await client.query("SELECT name, token_hash, address FROM server WHERE id = 1")).rows[0];
  assert.equal(srv.name, PUBLIC.server);
  assert.equal(srv.token_hash, null, "token_hash stripped");
  assert.equal(srv.address, null, "address stripped");

  // A restored instance can still enroll a new server (identity sequence set).
  await assert.doesNotReject(
    client.query("INSERT INTO server (name, status, created_at) VALUES ('new', 'trusted', 1) RETURNING id")
  );
});

// Boot the real server against a fresh DB + an empty BACKUP_DIR and drive the
// two HTTP routes: 404 before any backup exists, then correct serving once the
// sidecar's output (metadata + zip) is present. No pg_dump/zip needed here.
test("web routes serve the backup and 404 before it exists", async (t) => {
  const { url, drop } = await createTestDb();
  const backupDir = await mkdtemp(path.join(os.tmpdir(), "rs-backupdir-"));
  const port = 18500 + Math.floor(Math.random() * 1000);
  const base = `http://127.0.0.1:${port}`;
  const proc = spawn(process.execPath, [path.resolve(__dirname, "../server.js")], {
    env: { ...process.env, PORT: String(port), DATABASE_URL: url, BACKUP_DIR: backupDir, REDIS_URL: "" },
    stdio: "ignore",
  });
  t.after(async () => {
    proc.kill("SIGKILL");
    await drop();
    await rm(backupDir, { recursive: true, force: true });
  });

  // Wait for readiness (server runs migrations on boot).
  const deadline = Date.now() + 15000;
  for (;;) {
    try {
      if ((await fetch(`${base}/api/health`)).ok) break;
    } catch {
      /* not up yet */
    }
    if (Date.now() > deadline) throw new Error("server did not become ready");
    await new Promise((r) => setTimeout(r, 200));
  }

  // Before the first backup: both routes 404 cleanly (JSON, not a crash).
  const meta404 = await fetch(`${base}/api/backup`);
  assert.equal(meta404.status, 404);
  assert.equal((await meta404.json()).error, "no backup available yet");
  assert.equal((await fetch(`${base}/backup/racesow-db-latest.zip`)).status, 404);

  // Publish a backup the way the sidecar does (metadata + zip in BACKUP_DIR).
  const meta = { filename: "racesow-db-20260101.zip", bytes: 5, sha256: "a".repeat(64), download_url: "/backup/racesow-db-latest.zip" };
  const zipBytes = Buffer.from("PK!"); // arbitrary bytes; the route only streams the file
  await writeFile(path.join(backupDir, "racesow-db-latest.json"), JSON.stringify(meta));
  await writeFile(path.join(backupDir, "racesow-db-latest.zip"), zipBytes);

  const metaRes = await fetch(`${base}/api/backup`);
  assert.equal(metaRes.status, 200);
  assert.deepEqual(await metaRes.json(), meta);

  const zipRes = await fetch(`${base}/backup/racesow-db-latest.zip`);
  assert.equal(zipRes.status, 200);
  assert.match(zipRes.headers.get("content-type") || "", /application\/zip/);
  assert.match(zipRes.headers.get("content-disposition") || "", /attachment/);
  assert.deepEqual(Buffer.from(await zipRes.arrayBuffer()), zipBytes);
});
