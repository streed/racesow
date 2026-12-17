// Hardening tests for web/mappack.js: per-IP stream cap, idle-stream timeout,
// central-directory bounds, symlink containment. Hermetic (no Postgres).
import { test } from "node:test";
import assert from "node:assert/strict";
import path from "node:path";
import os from "node:os";
import fs from "node:fs";
import crypto from "node:crypto";
import { Writable } from "node:stream";
import { mkdtemp, rm, writeFile, symlink, mkdir } from "node:fs/promises";
import { createMapPack, pk3MapNames } from "../mappack.js";
import { listBspNames } from "../mapindex.js";

const QUIET = { log() {}, warn() {}, error() {} };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function zipWith(names, { cdSize, cdOff } = {}) {
  const parts = [], cds = [];
  let off = 0;
  for (const n of names) {
    const nb = Buffer.from(n);
    const lh = Buffer.alloc(30);
    lh.writeUInt32LE(0x04034b50, 0); lh.writeUInt16LE(20, 4); lh.writeUInt16LE(nb.length, 26);
    parts.push(lh, nb);
    const cd = Buffer.alloc(46);
    cd.writeUInt32LE(0x02014b50, 0); cd.writeUInt16LE(nb.length, 28); cd.writeUInt32LE(off, 42);
    cds.push(cd, nb);
    off += 30 + nb.length;
  }
  const cdb = Buffer.concat(cds);
  const e = Buffer.alloc(22);
  e.writeUInt32LE(0x06054b50, 0); e.writeUInt16LE(names.length, 8); e.writeUInt16LE(names.length, 10);
  e.writeUInt32LE(cdSize ?? cdb.length, 12); e.writeUInt32LE(cdOff ?? off, 16);
  return Buffer.concat([...parts, cdb, e]);
}

async function bigDir() {
  const dir = await mkdtemp(path.join(os.tmpdir(), "mappack-hard-"));
  await writeFile(path.join(dir, "a.pk3"), crypto.randomBytes(2_000_000));
  return dir;
}

// A res that is a real Writable (so pipeline can destroy it): stuck = the
// client's socket never reads, otherwise it reads at once (or `slow` ms/chunk).
function sinkRes({ stuck, slow = 0, onBytes }) {
  const res = new Writable({
    highWaterMark: 1,
    write(c, _e, cb) {
      onBytes?.(c.length);
      if (!stuck) (slow ? setTimeout(cb, slow) : cb());
    },
  });
  res.headers = {};
  res.set = (k, v) => { res.headers[k.toLowerCase()] = String(v); return res; };
  res.removeHeader = (k) => { delete res.headers[k.toLowerCase()]; };
  res.status = (c) => { res.statusCode = c; return res; };
  res.json = (o) => { res.body = o; return res; };
  res.statusCode = 200;
  res.sink = res;
  return res;
}

test("per-IP cap: a third stream from one IP is refused while another IP gets through", async (t) => {
  const dir = await bigDir();
  t.after(() => rm(dir, { recursive: true, force: true }));
  const pack = createMapPack({ dir, indexPath: path.join(dir, "i.json"), log: QUIET, maxStreams: 4, maxStreamsPerIp: 2, idleTimeoutMs: 60_000 });
  await pack.refresh();
  const held = [];
  for (let i = 0; i < 2; i++) {
    const r = sinkRes({ stuck: true });
    held.push([r, pack.handle({ method: "GET", headers: {}, ip: "10.0.0.1" }, r)]);
  }
  await sleep(30);
  const third = sinkRes({ stuck: true });
  await pack.handle({ method: "GET", headers: {}, ip: "10.0.0.1" }, third);
  assert.equal(third.statusCode, 503);
  assert.equal(third.headers["retry-after"], "120");
  assert.equal(third.headers["content-length"], undefined);

  const other = sinkRes({ stuck: true });
  const p = pack.handle({ method: "GET", headers: {}, ip: "10.0.0.2" }, other);
  await sleep(30);
  assert.equal(other.statusCode, 200, "a different IP is not starved");
  held.push([other, p]);
  for (const [r] of held) r.sink.destroy();
  await Promise.all(held.map(([, p]) => p.catch(() => {})));
});

test("per-IP slot is released when the stream closes", async (t) => {
  const dir = await bigDir();
  t.after(() => rm(dir, { recursive: true, force: true }));
  const pack = createMapPack({ dir, indexPath: path.join(dir, "i.json"), log: QUIET, maxStreams: 4, maxStreamsPerIp: 1, idleTimeoutMs: 60_000 });
  await pack.refresh();
  const a = sinkRes({ stuck: true });
  const pa = pack.handle({ method: "GET", headers: {}, ip: "10.0.0.1" }, a);
  await sleep(30);
  const blocked = sinkRes({ stuck: true });
  await pack.handle({ method: "GET", headers: {}, ip: "10.0.0.1" }, blocked);
  assert.equal(blocked.statusCode, 503);
  a.sink.destroy();
  await pa.catch(() => {});
  const again = sinkRes({ stuck: false });
  await pack.handle({ method: "GET", headers: {}, ip: "10.0.0.1" }, again);
  assert.equal(again.statusCode, 200, "slot came back after the close");
});

test("a stream that moves no bytes is destroyed after the idle timeout and its slot freed", async (t) => {
  const dir = await bigDir();
  t.after(() => rm(dir, { recursive: true, force: true }));
  const pack = createMapPack({ dir, indexPath: path.join(dir, "i.json"), log: QUIET, maxStreams: 1, maxStreamsPerIp: 1, idleTimeoutMs: 150 });
  await pack.refresh();
  const a = sinkRes({ stuck: true });
  const pa = pack.handle({ method: "GET", headers: {}, ip: "10.0.0.1" }, a);
  await sleep(30);
  const early = sinkRes({ stuck: true });
  await pack.handle({ method: "GET", headers: {}, ip: "10.0.0.9" }, early);
  assert.equal(early.statusCode, 503, "global slot is held while the stream is stuck");
  await pa; // resolves only because the watchdog aborted the pipeline
  assert.equal(a.sink.destroyed, true, "response destroyed");
  const after = sinkRes({ stuck: false });
  await pack.handle({ method: "GET", headers: {}, ip: "10.0.0.9" }, after);
  assert.equal(after.statusCode, 200, "slot released after the idle kill");
});

test("a slow but moving client is not killed by the idle timeout", async (t) => {
  const dir = await bigDir();
  t.after(() => rm(dir, { recursive: true, force: true }));
  const pack = createMapPack({ dir, indexPath: path.join(dir, "i.json"), log: QUIET, idleTimeoutMs: 500 });
  await pack.refresh();
  let got = 0;
  const res = sinkRes({ stuck: false, slow: 120, onBytes: (n) => (got += n) });
  // Range of ~300 KB: 5 chunks at 120ms each, so total ~600ms > idleTimeoutMs, each gap << it.
  await pack.handle({ method: "GET", headers: { range: "bytes=0-299999" }, ip: "10.0.0.1" }, res);
  assert.equal(got, 300000, "whole range delivered despite taking longer than the idle timeout");
});

test("oversized or out-of-range central directories yield no names and no big allocation", async (t) => {
  const dir = await mkdtemp(path.join(os.tmpdir(), "mappack-cd-"));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const ok = zipWith(["maps/ok.bsp"]);
  const cases = {
    "ok.pk3": [ok, ["ok"]],
    "huge.pk3": [zipWith(["maps/x.bsp"], { cdSize: 0x40000000 }), []],
    "offbeyond.pk3": [zipWith(["maps/x.bsp"], { cdOff: 0x7fffffff }), []],
    "overrun.pk3": [zipWith(["maps/x.bsp"], { cdSize: 5000 }), []],
  };
  for (const [name, [buf, want]] of Object.entries(cases)) {
    await writeFile(path.join(dir, name), buf);
    const rss0 = process.memoryUsage().rss;
    assert.deepEqual(await pk3MapNames(path.join(dir, name)), want, `pk3MapNames ${name}`);
    assert.deepEqual(listBspNames(path.join(dir, name)), want, `listBspNames ${name}`);
    assert.ok(process.memoryUsage().rss - rss0 < 200e6, `no huge allocation for ${name}`);
  }
  // A sparse 1.2 GB file whose EOCD claims the whole file is the directory.
  const f = path.join(dir, "sparse.pk3");
  const SIZE = 1_200_000_000;
  const fd = fs.openSync(f, "w");
  fs.ftruncateSync(fd, SIZE);
  const e = Buffer.alloc(22);
  e.writeUInt32LE(0x06054b50, 0); e.writeUInt16LE(1, 8); e.writeUInt16LE(1, 10);
  e.writeUInt32LE(SIZE - 23, 12); e.writeUInt32LE(1, 16);
  fs.writeSync(fd, e, 0, 22, SIZE - 22);
  fs.closeSync(fd);
  const rss0 = process.memoryUsage().rss;
  assert.deepEqual(await pk3MapNames(f), []);
  assert.deepEqual(listBspNames(f), []);
  assert.ok(process.memoryUsage().rss - rss0 < 200e6, "sparse bomb does not allocate");
});

test("a symlink pointing outside the map dir is left out of the archive; in-dir links and files are kept", async (t) => {
  const root = await mkdtemp(path.join(os.tmpdir(), "mappack-link-"));
  t.after(() => rm(root, { recursive: true, force: true }));
  const dir = path.join(root, "maps");
  await mkdir(dir);
  await writeFile(path.join(dir, "real.pk3"), zipWith(["maps/real.bsp"]));
  await writeFile(path.join(root, "secret.pk3"), "SECRET-OUTSIDE");
  await symlink(path.join(root, "secret.pk3"), path.join(dir, "escape.pk3"));
  await symlink("/etc/hostname", path.join(dir, "host.pk3"));
  await symlink(path.join(dir, "real.pk3"), path.join(dir, "inlink.pk3"));
  // Reaching the dir through a link must still work.
  const viaLink = path.join(root, "maps-link");
  await symlink(dir, viaLink);
  for (const d of [dir, viaLink]) {
    const pack = createMapPack({ dir: d, indexPath: path.join(root, `i-${path.basename(d)}.json`), log: QUIET });
    await pack.refresh();
    const names = pack.layout.entries.map((e) => e.name).filter((n) => n.endsWith(".pk3")).sort();
    assert.deepEqual(names, ["inlink.pk3", "real.pk3"]);
    assert.equal(pack.packFor("real").filename, "real.pk3");
  }
});
