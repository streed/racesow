// Hostile map packs must cost one map, not the heatmap sidecar. Covers the
// failure marker (a pack that will not parse is not retried every cycle), the
// worker isolation around generateMap, and the caps/markers in tools/bsp2gltf.
import { test } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import zlib from "node:zlib";
import { fileURLToPath } from "node:url";
import { spawnSync } from "node:child_process";
import { generateMap, generateMapIsolated, mapsWithoutImage, packSignature, isMarkedNoGeometry } from "../heatmap.js";

const BSP2GLTF = path.join(path.dirname(fileURLToPath(import.meta.url)), "..", "..", "tools", "bsp2gltf", "bsp2gltf.js");

// One-floor-triangle IBSP v46 (same layout as map-assets.test.js). `numelems`
// lets a test lie about the face's element count.
function makeBsp({ numelems = 3 } = {}) {
  const HEADER = 8 + 17 * 8, V = 44, F = 104;
  const vOff = HEADER, eOff = vOff + 3 * V, fOff = eOff + 12;
  const b = Buffer.alloc(fOff + F);
  b.write("IBSP", 0, "latin1");
  b.writeInt32LE(46, 4);
  const lump = (i, off, len) => { b.writeInt32LE(off, 8 + i * 8); b.writeInt32LE(len, 12 + i * 8); };
  lump(10, vOff, 3 * V); lump(11, eOff, 12); lump(13, fOff, F);
  [[0, 0, 0], [100, 0, 0], [0, 100, 0]].forEach((v, i) => {
    for (let k = 0; k < 3; k++) b.writeFloatLE(v[k], vOff + i * V + k * 4);
  });
  for (let i = 0; i < 3; i++) b.writeInt32LE(i, eOff + i * 4);
  b.writeInt32LE(1, fOff + 8); b.writeInt32LE(0, fOff + 12); b.writeInt32LE(3, fOff + 16);
  b.writeInt32LE(0, fOff + 20); b.writeInt32LE(numelems, fOff + 24);
  return b;
}

// Single-entry pk3; `deflate` stores the entry deflated (what a real pk3 does).
function makeZip(name, data, deflate = false) {
  const raw = deflate ? zlib.deflateRawSync(data, { level: 1 }) : data;
  const nameB = Buffer.from(name, "latin1");
  const lh = Buffer.alloc(30);
  lh.writeUInt32LE(0x04034b50, 0); lh.writeUInt16LE(20, 4); lh.writeUInt16LE(deflate ? 8 : 0, 8);
  lh.writeUInt32LE(raw.length, 18); lh.writeUInt32LE(data.length, 22); lh.writeUInt16LE(nameB.length, 26);
  const local = Buffer.concat([lh, nameB, raw]);
  const ch = Buffer.alloc(46);
  ch.writeUInt32LE(0x02014b50, 0); ch.writeUInt16LE(20, 4); ch.writeUInt16LE(20, 6); ch.writeUInt16LE(deflate ? 8 : 0, 10);
  ch.writeUInt32LE(raw.length, 20); ch.writeUInt32LE(data.length, 24); ch.writeUInt16LE(nameB.length, 28);
  const cd = Buffer.concat([ch, nameB]);
  const eocd = Buffer.alloc(22);
  eocd.writeUInt32LE(0x06054b50, 0); eocd.writeUInt16LE(1, 8); eocd.writeUInt16LE(1, 10);
  eocd.writeUInt32LE(cd.length, 12); eocd.writeUInt32LE(local.length, 16);
  return Buffer.concat([local, cd, eocd]);
}

function sandbox(t) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "isolation-"));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const d = { maps: path.join(root, "maps"), out: path.join(root, "out"), ghosts: path.join(root, "ghosts"), meshes: path.join(root, "meshes") };
  for (const p of Object.values(d)) fs.mkdirSync(p, { recursive: true });
  d.opts = { ghostDir: d.ghosts, outDir: d.out, mapsDir: d.maps };
  return d;
}
const putPack = (d, map, bsp, deflate = false) =>
  fs.writeFileSync(path.join(d.maps, `${map}.pk3`), makeZip(`maps/${map}.bsp`, bsp, deflate));

// mapsWithoutImage only needs client.query() to return the map table.
const stub = (rows) => ({ query: async () => ({ rows }) });
const sweep = (d, rows) => mapsWithoutImage(stub(rows), 10, { heatmapDir: d.out, mapsDir: d.maps });

test("a pack that will not parse is marked, and the image-less sweep skips it until the pack changes", async (t) => {
  const d = sandbox(t);
  putPack(d, "evil", Buffer.from("IBSP nonsense"));
  const rows = [{ id: 9, name: "evil" }];
  assert.deepEqual(await sweep(d, rows), [9], "unmarked: picked up");

  assert.equal(generateMap(9, "evil", d.opts), null);
  const marker = path.join(d.out, "9.nogeom");
  assert.match(fs.readFileSync(marker, "utf8"), /^evil\.pk3:\d+:\d+/, "marker names the pack, size and mtime");
  assert.deepEqual(await sweep(d, rows), [], "marked: not re-selected every cycle");

  // Replace the pack (different size): the marker no longer matches, so it retries.
  putPack(d, "evil", makeBsp());
  assert.deepEqual(await sweep(d, rows), [9]);
  assert.ok(generateMap(9, "evil", d.opts), "the fixed pack renders");
  assert.equal(fs.existsSync(marker), false, "success clears the marker");
});

test("a map with no pack at all is never marked", async (t) => {
  const d = sandbox(t);
  assert.equal(generateMap(10, "nopack", d.opts), null);
  assert.equal(fs.existsSync(path.join(d.out, "10.nogeom")), false);
  assert.equal(packSignature(d.maps, "nopack", d.out), "");
  assert.deepEqual(await sweep(d, [{ id: 10, name: "nopack" }]), [10]);
  // ...and when the pack arrives later it renders on the next cycle.
  putPack(d, "nopack", makeBsp());
  assert.ok(generateMap(10, "nopack", d.opts));
});

test("an existing image is never deleted by the marker logic", async (t) => {
  const d = sandbox(t);
  putPack(d, "ok", makeBsp());
  assert.ok(generateMap(11, "ok", d.opts));
  const png = path.join(d.out, "11.png");
  assert.ok(fs.existsSync(png));
  assert.deepEqual(await sweep(d, [{ id: 11, name: "ok" }]), [], "has an image: not selected");
});

test("isolated worker returns the same meta for a normal map", async (t) => {
  const d = sandbox(t);
  putPack(d, "fine", makeBsp());
  const meta = await generateMapIsolated(12, "fine", d.opts);
  assert.ok(meta);
  assert.equal(meta.mapBase, true);
  assert.ok(fs.existsSync(path.join(d.out, "12.png")));
  assert.equal(fs.existsSync(path.join(d.out, "12.nogeom")), false);
});

test("a worker that overruns its timeout is killed, marked, and the caller carries on", async (t) => {
  const d = sandbox(t);
  putPack(d, "slow", makeBsp());
  const t0 = Date.now();
  const meta = await generateMapIsolated(13, "slow", d.opts, { timeoutMs: 1 });
  assert.equal(meta, null);
  assert.ok(Date.now() - t0 < 5000, "returns promptly");
  assert.ok(isMarkedNoGeometry(d.out, 13, packSignature(d.maps, "slow", d.out)));
  assert.deepEqual(await sweep(d, [{ id: 13, name: "slow" }]), []);
  // The next map in the loop is unaffected.
  putPack(d, "next", makeBsp());
  assert.ok(await generateMapIsolated(14, "next", d.opts));
});

test("a worker that exhausts its heap limit is contained and marked", async (t) => {
  const d = sandbox(t);
  putPack(d, "greedy", makeBsp());
  // A 2 MB heap cannot even load the module: stands in for a parse that blows
  // through the real limit (the caught-nothing OOM case).
  const meta = await generateMapIsolated(15, "greedy", d.opts, { memMb: 2, timeoutMs: 20000 });
  assert.equal(meta, null);
  assert.ok(isMarkedNoGeometry(d.out, 15, packSignature(d.maps, "greedy", d.out)));
});

// --- tools/bsp2gltf ---------------------------------------------------------
const convert = (d, ...extra) => spawnSync(process.execPath, [BSP2GLTF, "--dir", d.maps, d.meshes, ...extra], { encoding: "utf8", timeout: 60_000 });

test("bsp2gltf rejects a face whose element count is a bomb, marks it, and skips it until the pack changes", async (t) => {
  const d = sandbox(t);
  putPack(d, "bomb", makeBsp({ numelems: 300000 }));
  let r = convert(d);
  assert.match(r.stdout, /ERR bomb \(bomb\.pk3\): face 0 has/, r.stdout);
  assert.equal(fs.existsSync(path.join(d.meshes, "bomb.glb")), false);
  const marker = path.join(d.meshes, ".bomb.failed");
  assert.ok(fs.existsSync(marker));

  r = convert(d);
  assert.match(r.stdout, /1 known-bad skipped, 0 failed/, r.stdout);
  r = convert(d, "--force");
  assert.match(r.stdout, /1 failed/, "--force retries");

  putPack(d, "bomb", makeBsp());
  r = convert(d);
  assert.match(r.stdout, /1 converted/, r.stdout);
  assert.ok(fs.existsSync(path.join(d.meshes, "bomb.glb")));
  assert.equal(fs.existsSync(marker), false, "success clears the marker");
});

test("bsp2gltf refuses a deflate bomb instead of inflating it", async (t) => {
  const d = sandbox(t);
  // 300 MiB of zeros deflates to ~1.3 MB; the cap is 256 MiB.
  putPack(d, "zipbomb", Buffer.alloc(300 * 1024 * 1024), true);
  assert.ok(fs.statSync(path.join(d.maps, "zipbomb.pk3")).size < 4 * 1024 * 1024);
  const r = convert(d);
  assert.match(r.stdout, /ERR zipbomb\.pk3: /, r.stdout);
  assert.ok(fs.existsSync(path.join(d.meshes, ".zipbomb.pk3.failed")), "pack-level marker");
});

test("bsp2gltf rejects elements that point past the emitted vertices", async (t) => {
  const d = sandbox(t);
  const bsp = makeBsp();
  bsp.writeInt32LE(0, 8 + 17 * 8 + 3 * 44 + 12 + 104 - 104 + 16); // numverts -> 0 (face at fOff+16)
  putPack(d, "dangling", bsp);
  const r = convert(d);
  assert.match(r.stdout, /ERR dangling .*element index/, r.stdout);
});
