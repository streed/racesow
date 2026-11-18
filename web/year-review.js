// Year in review: the numbers behind /year/:year and the admin preview.
//
// Year Y covers the half-open window [Dec 1 of Y-1, Dec 1 of Y) UTC, so the
// report is complete the instant it ships on Dec 1. Everything here is a pure
// read: buildYearReview() never writes, which is what makes the admin preview
// safe to open any time. Persistence (the frozen snapshot) lives in db.js.
//
// DATA HONESTY. Only `finish` carries real timestamps across the year; `race`
// (PBs) was stamped at import time for most history, and daily attempts only
// exist since run_activity_daily shipped. So the year's story is told from the
// finish log, and anything that is all-time (total players on the board) is
// labelled all-time in the payload (`allTime`) instead of being mixed in. Each
// section is its own query so one failing section can't blank the report.

export const YEAR_REVIEW_VERSION = 1;

const num = (v) => (v == null ? 0 : Number(v));

// Window for the report named `year`: Dec 1 (year-1) 00:00 UTC .. Dec 1 (year).
export function yearWindow(year) {
  const y = parseInt(year, 10);
  return {
    year: y,
    start: Math.floor(Date.UTC(y - 1, 11, 1) / 1000),
    end: Math.floor(Date.UTC(y, 11, 1) / 1000),
  };
}

// The report that is "upcoming" at `now`: the one whose Dec 1 hasn't passed.
// On/after Dec 1 2026 that is 2027's (the Year-End period has begun).
export function upcomingYear(now = Math.floor(Date.now() / 1000)) {
  const d = new Date(now * 1000);
  return d.getUTCMonth() === 11 ? d.getUTCFullYear() + 1 : d.getUTCFullYear();
}

// Unix second the report for `year` becomes due.
export const releaseAt = (year) => yearWindow(year).end;

// Blocked maps and generated (gen_) maps stay out of every list: they are not
// part of the pool players think of as "the maps".
const NOT_BLOCKED = `NOT EXISTS (SELECT 1 FROM map_block b WHERE b.map_id = f.map_id)`;
const NOT_GEN = `m.name NOT ILIKE 'gen\\_%'`;
// A player's identity for "unique players": the canonical representative, so
// one human on two names counts once.
const WHO = `COALESCE(p.canonical_id, p.id)`;

const REGION_CASE = `CASE
  WHEN sv.address ILIKE 'eu.%' OR sv.name ILIKE '%EU %' OR sv.name ILIKE '%EU' THEN 'EU'
  WHEN sv.address ILIKE 'us.%' OR sv.name ILIKE '%US %' OR sv.name ILIKE '%US' THEN 'US'
  ELSE 'Unknown' END`;

const FROM_FINISH = `FROM finish f
    JOIN player p ON p.id = f.player_id
    JOIN map m ON m.id = f.map_id
    LEFT JOIN server sv ON sv.id = f.server_id
   WHERE f.created_at >= $1 AND f.created_at < $2 AND ${NOT_BLOCKED} AND ${NOT_GEN}`;

async function section(out, key, fn) {
  try {
    out[key] = await fn();
  } catch (e) {
    out[key] = null;
    (out._errors ||= {})[key] = String(e?.message ?? e);
  }
}

// Build the report. `race` is the RaceDB (for .all/.one and display censoring).
export async function buildYearReview(race, year, { now = Math.floor(Date.now() / 1000) } = {}) {
  const w = yearWindow(year);
  const W = [w.start, w.end];
  const cnP = (name, id) => race._cn(name, id);
  const cnM = (name, id) => race._cnMap(name, id);
  const out = {
    version: YEAR_REVIEW_VERSION,
    year: w.year,
    window: { start: w.start, end: w.end },
    builtAt: now,
    // A preview is built before the window closes; the page says so.
    partial: now < w.end,
  };

  await section(out, "totals", async () => {
    const r = await race.one(
      `SELECT COUNT(*) finishes, COUNT(DISTINCT ${WHO}) players, COUNT(DISTINCT f.map_id) maps,
              COALESCE(SUM(f.time),0)::bigint raced_ms
         ${FROM_FINISH}`,
      W
    );
    const att = await race.one(
      `SELECT COALESCE(SUM(attempts),0)::bigint n, MIN(day)::text lo
         FROM run_activity_daily
        WHERE day >= (to_timestamp($1) AT TIME ZONE 'UTC')::date
          AND day <  (to_timestamp($2) AT TIME ZONE 'UTC')::date`,
      W
    );
    // "New" = first-ever finish falls inside the window.
    const fresh = await race.one(
      `SELECT COUNT(*) n FROM (
         SELECT ${WHO} who, MIN(f.created_at) first_at
           FROM finish f JOIN player p ON p.id = f.player_id
          GROUP BY 1) t
        WHERE first_at >= $1 AND first_at < $2`,
      W
    );
    const players = num(r.players);
    return {
      finishes: num(r.finishes),
      players,
      newPlayers: num(fresh.n),
      returningPlayers: Math.max(players - num(fresh.n), 0),
      maps: num(r.maps),
      racedSeconds: Math.round(num(r.raced_ms) / 1000),
      // Attempts only exist from `attemptsFrom`; the page says so rather than
      // implying a full year of attempt counting.
      attempts: num(att.n),
      attemptsFrom: att.lo || null,
    };
  });

  await section(out, "allTime", async () => {
    const r = await race.one(
      `SELECT (SELECT COUNT(*) FROM player) players,
              (SELECT COUNT(*) FROM map) maps,
              (SELECT COALESCE(SUM(finishes),0) FROM run_tally) finishes,
              (SELECT COALESCE(SUM(attempts),0) FROM run_tally) attempts`
    );
    return {
      players: num(r.players),
      maps: num(r.maps),
      finishes: num(r.finishes),
      attempts: num(r.attempts),
    };
  });

  await section(out, "byMonth", async () => {
    const rows = await race.all(
      `SELECT to_char(to_timestamp(f.created_at) AT TIME ZONE 'UTC','YYYY-MM') ym,
              COUNT(*) finishes, COUNT(DISTINCT ${WHO}) players
         ${FROM_FINISH} GROUP BY 1 ORDER BY 1`,
      W
    );
    return rows.map((r) => ({ month: r.ym, finishes: num(r.finishes), players: num(r.players) }));
  });

  await section(out, "rhythm", async () => {
    const hours = Array(24).fill(0);
    const dows = Array(7).fill(0); // Mon=0..Sun=6
    const rows = await race.all(
      `SELECT EXTRACT(HOUR FROM to_timestamp(f.created_at) AT TIME ZONE 'UTC')::int h,
              ((EXTRACT(ISODOW FROM to_timestamp(f.created_at) AT TIME ZONE 'UTC')::int) - 1) d,
              COUNT(*) n ${FROM_FINISH} GROUP BY 1,2`,
      W
    );
    for (const r of rows) {
      hours[r.h] += num(r.n);
      dows[r.d] += num(r.n);
    }
    const best = (a) => a.indexOf(Math.max(...a));
    const day = await race.one(
      `SELECT (to_timestamp(f.created_at) AT TIME ZONE 'UTC')::date::text AS day, COUNT(*) AS n
         ${FROM_FINISH} GROUP BY 1 ORDER BY n DESC, 1 LIMIT 1`,
      W
    );
    return {
      hoursUtc: hours,
      weekdays: dows,
      peakHourUtc: best(hours),
      peakWeekday: best(dows),
      busiestDay: day ? { day: day.day, finishes: num(day.n) } : null,
    };
  });

  await section(out, "regions", async () => {
    const rows = await race.all(
      `SELECT ${REGION_CASE} region, COUNT(*) finishes, COUNT(DISTINCT ${WHO}) players
         ${FROM_FINISH} GROUP BY 1 ORDER BY finishes DESC`,
      W
    );
    return rows.map((r) => ({ region: r.region, finishes: num(r.finishes), players: num(r.players) }));
  });

  await section(out, "topMaps", async () => {
    const rows = await race.all(
      `SELECT f.map_id id, m.name, COUNT(*) finishes, COUNT(DISTINCT ${WHO}) players
         ${FROM_FINISH} GROUP BY f.map_id, m.name ORDER BY finishes DESC, m.name LIMIT 10`,
      W
    );
    return rows.map((r) => ({ id: num(r.id), name: cnM(r.name, r.id), finishes: num(r.finishes), players: num(r.players) }));
  });

  await section(out, "mostContested", async () => {
    const rows = await race.all(
      `SELECT f.map_id id, m.name, COUNT(DISTINCT ${WHO}) players, COUNT(*) finishes
         ${FROM_FINISH} GROUP BY f.map_id, m.name HAVING COUNT(DISTINCT ${WHO}) >= 2
        ORDER BY players DESC, finishes DESC, m.name LIMIT 5`,
      W
    );
    return rows.map((r) => ({ id: num(r.id), name: cnM(r.name, r.id), players: num(r.players), finishes: num(r.finishes) }));
  });

  await section(out, "topPlayers", async () => {
    const rows = await race.all(
      `SELECT ${WHO} id, MAX(p.name) name, COUNT(*) finishes, COUNT(DISTINCT f.map_id) maps,
              COALESCE(SUM(f.time),0)::bigint raced_ms
         ${FROM_FINISH} GROUP BY ${WHO} ORDER BY finishes DESC, id LIMIT 10`,
      W
    );
    return rows.map((r) => ({
      id: num(r.id), name: cnP(r.name, r.id), finishes: num(r.finishes),
      maps: num(r.maps), racedSeconds: Math.round(num(r.raced_ms) / 1000),
    }));
  });

  // Records: a finish that beat everything on its map before it. "Before" is the
  // earlier finishes PLUS earlier PBs, since the finish log is younger than the
  // map history. A first-ever finish has nothing to beat, so it opens a map
  // (counted separately) rather than setting a record.
  await section(out, "records", async () => {
    const rows = await race.all(
      `WITH x AS (
         SELECT f.id, ${WHO} who, p.name, f.map_id, m.name map, f.time, f.created_at,
                LEAST(
                  MIN(f.time) OVER (PARTITION BY f.map_id ORDER BY f.created_at, f.id
                                    ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING),
                  (SELECT MIN(r.time) FROM race r WHERE r.map_id = f.map_id AND r.created_at < f.created_at)
                ) prev
           FROM finish f JOIN player p ON p.id = f.player_id JOIN map m ON m.id = f.map_id
          WHERE ${NOT_BLOCKED} AND ${NOT_GEN})
       SELECT * FROM x WHERE created_at >= $1 AND created_at < $2`,
      W
    );
    const set = rows.filter((r) => r.prev != null && r.time < r.prev);
    const opened = rows.filter((r) => r.prev == null);
    const byWho = new Map();
    for (const r of set) {
      const e = byWho.get(num(r.who)) || { id: num(r.who), name: r.name, n: 0 };
      e.n++;
      byWho.set(num(r.who), e);
    }
    const byMap = new Map();
    for (const r of set) {
      const e = byMap.get(num(r.map_id)) || { id: num(r.map_id), name: r.map, n: 0 };
      e.n++;
      byMap.set(num(r.map_id), e);
    }
    const margin = set
      .map((r) => ({ ...r, gap: num(r.prev) - num(r.time) }))
      .filter((r) => r.gap > 0);
    const big = [...margin].sort((a, b) => b.gap - a.gap)[0];
    const tight = [...margin].sort((a, b) => a.gap - b.gap)[0];
    const pick = (r) => r && {
      player: { id: num(r.who), name: cnP(r.name, r.who) },
      map: { id: num(r.map_id), name: cnM(r.map, r.map_id) },
      timeMs: num(r.time), previousMs: num(r.prev), gapMs: r.gap,
      at: num(r.created_at),
    };
    return {
      set: set.length,
      mapsOpened: opened.length,
      mapsWithRecords: byMap.size,
      holders: [...byWho.values()].sort((a, b) => b.n - a.n || a.id - b.id).slice(0, 5)
        .map((e) => ({ id: e.id, name: cnP(e.name, e.id), records: e.n })),
      mostBroken: [...byMap.values()].sort((a, b) => b.n - a.n || a.id - b.id).slice(0, 5)
        .map((e) => ({ id: e.id, name: cnM(e.name, e.id), records: e.n })),
      biggestMargin: pick(big),
      closestCall: pick(tight),
    };
  });

  await section(out, "achievements", async () => {
    const a = await race.one(
      `SELECT COUNT(*) n, COUNT(DISTINCT player_id) players
         FROM player_achievement WHERE awarded_at >= $1 AND awarded_at < $2`,
      W
    );
    const top = await race.all(
      `SELECT a.title, COUNT(*) n
         FROM player_achievement pa JOIN achievement a ON a.id = pa.achievement_id
        WHERE pa.awarded_at >= $1 AND pa.awarded_at < $2
        GROUP BY a.id, a.title ORDER BY n DESC, a.title LIMIT 5`,
      W
    );
    return { awarded: num(a.n), players: num(a.players), mostEarned: top.map((r) => ({ title: r.title, n: num(r.n) })) };
  });

  await section(out, "tournaments", async () => {
    const rows = await race.all(
      `SELECT t.slug, t.name, t.starts_at, t.ends_at,
              (SELECT COUNT(*) FROM tournament_entrant e WHERE e.tournament_id = t.id) entrants,
              (SELECT p.id FROM tournament_trophy tt JOIN player p ON p.id = tt.player_id
                WHERE tt.tournament_id = t.id AND tt.place = 1 LIMIT 1) winner_id,
              (SELECT p.name FROM tournament_trophy tt JOIN player p ON p.id = tt.player_id
                WHERE tt.tournament_id = t.id AND tt.place = 1 LIMIT 1) winner
         FROM tournament t
        WHERE t.status = 'finalized' AND t.ends_at > $1 AND t.ends_at <= $2
        ORDER BY t.ends_at`,
      W
    );
    return rows.map((r) => ({
      slug: r.slug, name: r.name, entrants: num(r.entrants), endedAt: num(r.ends_at),
      winner: r.winner ? { id: num(r.winner_id), name: cnP(r.winner, r.winner_id) } : null,
    }));
  });

  return out;
}

// The year whose report is DUE at `now`: the latest one whose Dec 1 has passed.
export function dueYear(now = Math.floor(Date.now() / 1000)) {
  const y = new Date(now * 1000).getUTCFullYear();
  return now >= releaseAt(y) ? y : y - 1;
}

// The Dec 1 job. Idempotent, safe to call every few minutes from every web
// replica (the store's ON CONFLICT + published lock make a double run a no-op).
//
//   no row for the due year            -> build the FINAL numbers and publish
//   draft generated BEFORE the window
//     closed (a stale pre-release one) -> rebuild final and publish
//   draft generated AFTER the window   -> an admin pulled/regenerated it on
//     purpose; leave it alone
//   already published                  -> nothing
//
// Returns { action, year } so the caller can log only the interesting outcomes.
export async function runYearReviewSweep(race, now = Math.floor(Date.now() / 1000)) {
  const year = dueYear(now);
  if (year < 2000 || now < releaseAt(year)) return { action: "not-due", year };
  const row = await race.yearReviewAdmin(year);
  if (row?.publishedAt) return { action: "already-published", year };
  if (row && row.generatedAt >= row.windowEnd) return { action: "held-by-admin", year };
  const payload = await buildYearReview(race, year, { now });
  const stored = await race.yearReviewStore(year, yearWindow(year), payload, now);
  if (stored !== "stored") return { action: "already-published", year };
  await race.yearReviewSetPublished(year, true, now);
  return { action: "published", year, errors: payload._errors || null };
}
