// defaultKey must not let two different queries share a Redis entry (cache
// poisoning), and the middleware must honour a null key as "bypass".
import { test } from "node:test";
import assert from "node:assert/strict";
import { cache, defaultKey } from "../cache.js";

test("an encoded '&' in a value no longer collides with a real second param", () => {
  const forged = defaultKey({ path: "/players", query: { order: "desc&sort=name" } });
  const real = defaultKey({ path: "/players", query: { sort: "name", order: "desc" } });
  assert.notEqual(forged, real);
});

test("param order does not change the key", () => {
  assert.equal(
    defaultKey({ path: "/x", query: { a: "1", b: "2" } }),
    defaultKey({ path: "/x", query: { b: "2", a: "1" } })
  );
});

test("arrays, objects and other non-strings are uncacheable", () => {
  assert.equal(defaultKey({ path: "/x", query: { a: ["1", "2"] } }), null);
  assert.equal(defaultKey({ path: "/x", query: { a: { x: "1" } } }), null);
  assert.equal(defaultKey({ path: "/x", query: { a: "1", b: undefined } }), null);
});

test("plain keys keep the historical shape", () => {
  assert.equal(defaultKey({ path: "/blog", query: { limit: "10" } }), "/blog?limit=10");
  assert.equal(defaultKey({ path: "/blog", query: {} }), "/blog");
  assert.equal(defaultKey({ path: "/blog" }), "/blog");
});

test("a lone surrogate (URIError) yields null instead of throwing", () => {
  assert.equal(defaultKey({ path: "/x", query: { a: "\ud800" } }), null);
});

test("a key fn returning null bypasses the cache", () => {
  const headers = {};
  const origSend = () => {};
  const res = { send: origSend, set: (k, v) => { headers[k] = v; }, get: () => undefined, on() {} };
  let nexted = 0;
  cache(60, { key: () => null })({ path: "/x", query: {} }, res, () => { nexted++; });
  assert.equal(nexted, 1);
  assert.equal(res.send, origSend);
  assert.equal(headers["X-Cache"], undefined);
});
