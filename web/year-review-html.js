// Server-side renderer for a year-in-review payload. ONE renderer feeds both the
// public /year/:year page (the API returns this HTML, the SPA inserts it — same
// pattern as the blog) and the admin preview, so what an admin approves is
// byte-for-byte what players get. Every dynamic value is escaped here; the
// client must never build this markup itself.
//
// The block is self-contained (scoped <style>, colours via currentColor and
// translucent fills) so it reads on the dark site and inside the admin shell
// alike without either stylesheet knowing about it.

const esc = (v) =>
  String(v ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
const nf = (n) => Number(n || 0).toLocaleString("en-US");
const MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
const DAYS = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"];

function fmtTime(ms) {
  ms = Math.max(0, Math.round(Number(ms) || 0));
  const m = Math.floor(ms / 60000);
  const s = Math.floor((ms % 60000) / 1000);
  const r = ms % 1000;
  return `${m}:${String(s).padStart(2, "0")}.${String(r).padStart(3, "0")}`;
}
function fmtDuration(sec) {
  sec = Math.round(Number(sec) || 0);
  const d = Math.floor(sec / 86400), h = Math.floor((sec % 86400) / 3600), m = Math.floor((sec % 3600) / 60);
  if (d) return `${d}d ${h}h`;
  if (h) return `${h}h ${m}m`;
  return `${m}m`;
}
function fmtDay(iso) {
  const [y, m, d] = String(iso).split("-").map(Number);
  return `${MONTHS[m - 1]} ${d}, ${y}`;
}
const monthLabel = (ym) => MONTHS[Number(String(ym).slice(5, 7)) - 1] + " " + String(ym).slice(2, 4);

const link = (path, text) => `<a data-nav="#${path}" href="${path}">${esc(text)}</a>`;
const playerLink = (p) => (p && p.id ? link(`/player/${p.id}`, p.name) : esc(p?.name));
const mapLink = (m) => (m && m.id ? link(`/map/${m.id}`, m.name) : esc(m?.name));

function bars(values, labels, { highlight = -1 } = {}) {
  const max = Math.max(1, ...values);
  return `<div class="yir-bars">${values
    .map(
      (v, i) => `<div class="yir-bar${i === highlight ? " hi" : ""}" title="${esc(labels[i])}: ${nf(v)}">
        <i style="height:${Math.max(2, Math.round((v / max) * 100))}%"></i><span>${esc(labels[i])}</span></div>`
    )
    .join("")}</div>`;
}

function stat(label, value, sub = "") {
  return `<div class="yir-stat"><b>${esc(value)}</b><span>${esc(label)}</span>${sub ? `<small>${esc(sub)}</small>` : ""}</div>`;
}

function rank(rows, render) {
  if (!rows || !rows.length) return `<p class="yir-none">Nothing to show yet.</p>`;
  return `<ol class="yir-rank">${rows.map((r) => `<li>${render(r)}</li>`).join("")}</ol>`;
}

const STYLE = `<style>
.yir{max-width:920px;margin:0 auto;line-height:1.45}
.yir h2{margin:34px 0 10px;font-size:1.25em;letter-spacing:.04em;text-transform:uppercase}
.yir h2 small{font-weight:400;opacity:.6;text-transform:none;letter-spacing:0;margin-left:8px}
.yir-hero{padding:22px 0 6px}
.yir-hero h1{margin:0;font-size:2.4em;line-height:1.05}
.yir-hero p{margin:6px 0 0;opacity:.75}
.yir-banner{margin:14px 0;padding:10px 14px;border:1px solid currentColor;border-radius:6px;background:rgba(255,170,0,.12)}
.yir-grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(160px,1fr));gap:12px;margin:14px 0}
.yir-stat{padding:14px;border-radius:8px;background:rgba(128,128,128,.12);display:flex;flex-direction:column;gap:2px}
.yir-stat b{font-size:1.7em;line-height:1.1}
.yir-stat span{opacity:.75}
.yir-stat small{opacity:.55}
.yir-cols{display:grid;grid-template-columns:repeat(auto-fit,minmax(280px,1fr));gap:18px}
.yir-rank{margin:0;padding-left:1.6em}
.yir-rank li{padding:3px 0}
.yir-rank em{font-style:normal;opacity:.65;margin-left:6px}
.yir-bars{display:flex;align-items:flex-end;gap:3px;height:140px;margin:10px 0 24px}
.yir-bar{flex:1;height:100%;display:flex;flex-direction:column;justify-content:flex-end;align-items:center;min-width:0}
.yir-bar i{display:block;width:100%;background:currentColor;opacity:.45;border-radius:2px 2px 0 0}
.yir-bar.hi i{opacity:.95}
.yir-bar span{font-size:.65em;opacity:.65;margin-top:3px;white-space:nowrap}
.yir-card{padding:14px;border-radius:8px;background:rgba(128,128,128,.12)}
.yir-card p{margin:4px 0}
.yir-none{opacity:.55;margin:4px 0}
.yir-foot{margin-top:34px;opacity:.55;font-size:.85em}
</style>`;

// `payload` is a buildYearReview() result. `opts.preview` adds the banner an
// admin sees before the report is published.
export function renderYearReview(payload, { preview = false } = {}) {
  const p = payload || {};
  const t = p.totals;
  const parts = [STYLE, `<div class="yir">`];

  const from = fmtDay(new Date(p.window.start * 1000).toISOString().slice(0, 10));
  const to = fmtDay(new Date((p.window.end - 1) * 1000).toISOString().slice(0, 10));
  parts.push(`<div class="yir-hero"><h1>${esc(p.year)} in review</h1><p>${esc(from)} – ${esc(to)}</p></div>`);
  if (preview || p.partial) {
    parts.push(
      `<div class="yir-banner">${preview ? "<b>Preview.</b> " : ""}Built ${esc(
        new Date(p.builtAt * 1000).toISOString().slice(0, 16).replace("T", " ")
      )} UTC${p.partial ? " — the year is not over yet, so these numbers are still moving." : "."}</div>`
    );
  }

  if (t) {
    parts.push(`<h2>The playerbase</h2><div class="yir-grid">
      ${stat("players raced", nf(t.players), `${nf(t.newPlayers)} new · ${nf(t.returningPlayers)} returning`)}
      ${stat("runs finished", nf(t.finishes))}
      ${stat("maps raced", nf(t.maps))}
      ${stat("time on the clock", fmtDuration(t.racedSeconds))}
      ${t.attempts ? stat("attempts logged", nf(t.attempts), t.attemptsFrom ? `counted since ${fmtDay(t.attemptsFrom)}` : "") : ""}
    </div>`);
  }
  if (p.allTime) {
    const a = p.allTime;
    parts.push(`<p class="yir-none">All-time, the site has ${nf(a.players)} players on the board across ${nf(a.maps)} maps and ${nf(a.finishes)} finishes.</p>`);
  }
  if (p.byMonth && p.byMonth.length) {
    parts.push(`<h2>Month by month <small>runs finished</small></h2>`);
    parts.push(bars(p.byMonth.map((m) => m.finishes), p.byMonth.map((m) => monthLabel(m.month))));
  }
  if (p.rhythm) {
    const r = p.rhythm;
    parts.push(`<h2>When we raced <small>UTC</small></h2><div class="yir-cols"><div>
      ${bars(r.hoursUtc, r.hoursUtc.map((_, h) => String(h)), { highlight: r.peakHourUtc })}
      <p class="yir-none">Busiest hour: ${String(r.peakHourUtc).padStart(2, "0")}:00 UTC</p></div><div>
      ${bars(r.weekdays, DAYS, { highlight: r.peakWeekday })}
      <p class="yir-none">Busiest weekday: ${DAYS[r.peakWeekday]}${
        r.busiestDay ? ` · biggest day ${esc(fmtDay(r.busiestDay.day))} (${nf(r.busiestDay.finishes)} runs)` : ""
      }</p></div></div>`);
  }
  if (p.regions && p.regions.length > 1) {
    parts.push(`<p class="yir-none">By region: ${p.regions
      .map((g) => `${esc(g.region)} ${nf(g.finishes)} runs / ${nf(g.players)} players`)
      .join(" · ")}</p>`);
  }

  parts.push(`<h2>The maps</h2><div class="yir-cols"><div><b>Most-raced</b>${rank(
    p.topMaps, (m) => `${mapLink(m)}<em>${nf(m.finishes)} runs · ${nf(m.players)} players</em>`
  )}</div><div><b>Most contested</b>${rank(
    p.mostContested, (m) => `${mapLink(m)}<em>${nf(m.players)} different players</em>`
  )}</div></div>`);

  parts.push(`<h2>The regulars</h2>${rank(
    p.topPlayers,
    (r) => `${playerLink(r)}<em>${nf(r.finishes)} runs · ${nf(r.maps)} maps · ${esc(fmtDuration(r.racedSeconds))} raced</em>`
  )}`);

  if (p.records) {
    const r = p.records;
    const moment = (label, m) =>
      m
        ? `<div class="yir-card"><b>${esc(label)}</b><p>${playerLink(m.player)} on ${mapLink(m.map)}</p>
           <p>${esc(fmtTime(m.previousMs))} → <b>${esc(fmtTime(m.timeMs))}</b> (−${esc(fmtTime(m.gapMs))})</p></div>`
        : "";
    parts.push(`<h2>Records</h2><div class="yir-grid">
      ${stat("records set", nf(r.set))}
      ${stat("maps with a new record", nf(r.mapsWithRecords))}
      ${stat("maps first finished", nf(r.mapsOpened))}</div>
      <div class="yir-cols">${moment("Biggest margin", r.biggestMargin)}${moment("Closest call", r.closestCall)}</div>
      <div class="yir-cols"><div><b>Record holders</b>${rank(r.holders, (h) => `${playerLink(h)}<em>${nf(h.records)} records</em>`)}</div>
      <div><b>Most-broken maps</b>${rank(r.mostBroken, (m) => `${mapLink(m)}<em>${nf(m.records)} records</em>`)}</div></div>`);
  }

  if (p.tournaments && p.tournaments.length) {
    parts.push(`<h2>Tournaments</h2>${rank(
      p.tournaments,
      (x) => `${link(`/tournaments/${x.slug}`, x.name)}<em>${nf(x.entrants)} entrants${x.winner ? " · won by " : ""}</em>${x.winner ? playerLink(x.winner) : ""}`
    )}`);
  }
  if (p.achievements && p.achievements.awarded) {
    const a = p.achievements;
    parts.push(`<h2>Awards</h2><p>${nf(a.awarded)} achievements were earned by ${nf(a.players)} players.</p>${rank(
      a.mostEarned, (x) => `${esc(x.title)}<em>${nf(x.n)}×</em>`
    )}`);
  }

  parts.push(`<p class="yir-foot">Counts cover the run log for this window. Generated and blocked maps are left out.</p></div>`);
  return parts.join("");
}
