// escXml feeds hand-built SVG that resvg parses as strict XML 1.0: one illegal
// code point in a player/server name used to turn the whole card into a 500.
import { test } from "node:test";
import assert from "node:assert/strict";
import { escXml, renderServerCardPng } from "../og-image.js";

test("escXml drops XML-illegal code points", () => {
  assert.equal(escXml("a￾b￿c"), "abc");
  assert.equal(escXml("a\u0000b\u001fc\u007fd"), "abcd");
  assert.equal(escXml("x\ud800y"), "xy"); // lone high surrogate
  assert.equal(escXml("x\udc00y"), "xy"); // lone low surrogate
  assert.equal(escXml("\ud800𐀀"), "𐀀"); // stray high, then a valid pair
});

test("escXml keeps valid astral characters and ordinary text", () => {
  assert.equal(escXml("go \u{1F680}!"), "go \u{1F680}!");
  assert.equal(escXml("café ü"), "café ü");
  assert.equal(escXml(null), "");
  assert.equal(escXml(undefined), "");
});

test("escXml escapes markup characters", () => {
  assert.equal(escXml(`a&b<c>d"e'f`), "a&amp;b&lt;c&gt;d&quot;e&#39;f");
});

test("a server card with U+FFFE in a player name still renders", async () => {
  const png = await renderServerCardPng({
    name: "srv", online: true, map: "m", maxclients: 16,
    players: [{ name: "good", ping: 1 }, { name: "bad￾name￿\ud800", ping: 2 }],
  });
  assert.ok(png.length > 1000);
});
