// Resource limits in bsp.js: hostile (tiny) BSPs must be refused or bounded
// quickly instead of hanging / exhausting the heap. Fixtures are built in memory.
import { test } from "node:test";
import assert from "node:assert/strict";
import { parseSlick, parseBsp, renderMapBase } from "../bsp.js";

const SOLID = 1;

// A BSP with one 6-sided box brush's sides, and `nBrushes` brushes that ALL
// point at those same 6 sides (the "same sides, many brushes" bomb).
function slickBomb(nBrushes) {
  const HEADER = 8 + 18 * 8;
  const planes = [
    [[1, 0, 0], 128], [[-1, 0, 0], 0], [[0, 1, 0], 128], [[0, -1, 0], 0], [[0, 0, 1], 16], [[0, 0, -1], 0],
  ];
  const shOff = HEADER, plOff = shOff + 72, brOff = plOff + planes.length * 16;
  const bsOff = brOff + nBrushes * 12;
  const buf = Buffer.alloc(bsOff + planes.length * 8);
  buf.write("IBSP", 0, "latin1"); buf.writeInt32LE(46, 4);
  const setLump = (i, off, len) => { buf.writeInt32LE(off, 8 + i * 8); buf.writeInt32LE(len, 8 + i * 8 + 4); };
  setLump(1, shOff, 72); setLump(2, plOff, planes.length * 16);
  setLump(8, brOff, nBrushes * 12); setLump(9, bsOff, planes.length * 8);
  buf.writeInt32LE(0, shOff + 64); buf.writeInt32LE(SOLID, shOff + 68);
  planes.forEach(([n, d], i) => {
    const o = plOff + i * 16;
    buf.writeFloatLE(n[0], o); buf.writeFloatLE(n[1], o + 4); buf.writeFloatLE(n[2], o + 8); buf.writeFloatLE(d, o + 12);
    buf.writeInt32LE(i, bsOff + i * 8); buf.writeInt32LE(0, bsOff + i * 8 + 4);
  });
  for (let b = 0; b < nBrushes; b++) {
    buf.writeInt32LE(0, brOff + b * 12); buf.writeInt32LE(6, brOff + b * 12 + 4); buf.writeInt32LE(0, brOff + b * 12 + 8);
  }
  return buf;
}

// Render-side BSP: 3 verts, `nElems` elems (all 0,1,2,...), `nFaces` planar
// faces that ALL name the same elems range.
function faceBomb(nFaces, nElems) {
  const V = 44, F = 104, HEADER = 8 + 17 * 8;
  const vOff = HEADER, eOff = vOff + 3 * V, fOff = eOff + nElems * 4;
  const buf = Buffer.alloc(fOff + nFaces * F);
  buf.write("IBSP", 0, "latin1"); buf.writeInt32LE(46, 4);
  const setLump = (i, off, len) => { buf.writeInt32LE(off, 8 + i * 8); buf.writeInt32LE(len, 8 + i * 8 + 4); };
  setLump(10, vOff, 3 * V); setLump(11, eOff, nElems * 4); setLump(13, fOff, nFaces * F);
  [[0, 0, 0], [100, 0, 0], [0, 100, 0]].forEach((p, i) => {
    buf.writeFloatLE(p[0], vOff + i * V); buf.writeFloatLE(p[1], vOff + i * V + 4); buf.writeFloatLE(p[2], vOff + i * V + 8);
  });
  for (let i = 0; i < nElems; i++) buf.writeInt32LE(i % 3, eOff + i * 4);
  for (let f = 0; f < nFaces; f++) {
    const o = fOff + f * F;
    buf.writeInt32LE(1, o + 8); buf.writeInt32LE(0, o + 12); buf.writeInt32LE(3, o + 16);
    buf.writeInt32LE(0, o + 20); buf.writeInt32LE(nElems, o + 24);
  }
  return buf;
}

test("slick bomb: many brushes reusing the same sides returns null fast", () => {
  const buf = slickBomb(5000);
  const opts = {};
  const t0 = Date.now();
  assert.equal(parseSlick(buf, opts), null);
  assert.ok(Date.now() - t0 < 4000, `took ${Date.now() - t0} ms`);
  assert.equal(opts.exceeded, "raster");
});

test("a handful of brushes sharing sides is still measured normally", () => {
  const r = parseSlick(slickBomb(3));
  assert.equal(r.frac, 0);
  assert.equal(r.cells, 36864);
});

test("parseSlick returns null once the deadline has passed", () => {
  const opts = { deadlineAt: Date.now() - 1 };
  assert.equal(parseSlick(slickBomb(3), opts), null);
  assert.equal(opts.exceeded, "deadline");
  const opts2 = { deadlineMs: 60_000 };
  assert.notEqual(parseSlick(slickBomb(3), opts2), null);
});

test("parseBsp: faces sharing one huge elems range return null fast", () => {
  const t0 = Date.now();
  assert.equal(parseBsp(faceBomb(2000, 30000)), null);
  assert.ok(Date.now() - t0 < 2000);
});

test("parseBsp: a normal map still parses", () => {
  const g = parseBsp(faceBomb(2, 6)); // elems 0,1,2,0,1,2 -> 2 tris per face
  assert.equal(g.tris.length, 4);
});

test("renderMapBase stops at its fill budget instead of grinding", () => {
  const S = 128;
  const n = 5000; // each canvas-sized triangle ~ S*S/2 px; budget is 1000 * S*S
  const vx = new Float32Array([0, 1e4, 0]), vy = new Float32Array([0, 0, 1e4]), vz = new Float32Array([0, 0, 0]);
  const tris = [], kinds = [];
  for (let i = 0; i < n * 8; i++) { tris.push([0, 1, 2]); kinds.push("floor"); }
  const t0 = Date.now();
  const rgba = new Uint8Array(S * S * 4);
  const ok = renderMapBase(rgba, S, { minX: 0, minY: 0, maxX: 1e4, maxY: 1e4 }, { ox: 0, oy: 0, fw: S, fh: S }, { vx, vy, vz, tris, kinds });
  assert.ok(Date.now() - t0 < 5000);
  assert.equal(ok, false);
});

test("renderMapBase budgets a wall line with absurd coordinates", () => {
  const S = 64;
  const vx = new Float32Array([0, 3e38, 0]), vy = new Float32Array([0, 0, 1]), vz = new Float32Array([0, 0, 0]);
  const t0 = Date.now();
  const ok = renderMapBase(new Uint8Array(S * S * 4), S, { minX: 0, minY: 0, maxX: 100, maxY: 100 }, { ox: 0, oy: 0, fw: S, fh: S },
    { vx, vy, vz, tris: [[0, 1, 2]], kinds: ["wall"] });
  assert.ok(Date.now() - t0 < 2000);
  assert.equal(ok, false);
});

test("renderMapBase on ordinary geometry completes and returns true", () => {
  const S = 64;
  const vx = new Float32Array([0, 100, 0]), vy = new Float32Array([0, 0, 100]), vz = new Float32Array([0, 0, 0]);
  const rgba = new Uint8Array(S * S * 4);
  const ok = renderMapBase(rgba, S, { minX: 0, minY: 0, maxX: 100, maxY: 100 }, { ox: 0, oy: 0, fw: S, fh: S },
    { vx, vy, vz, tris: [[0, 1, 2]], kinds: ["floor"] });
  assert.equal(ok, true);
  assert.ok(rgba.some((v) => v !== 0));
});
