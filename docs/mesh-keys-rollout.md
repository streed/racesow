# Per-node mesh keys (Ed25519): rollout

**What changed.** The mesh used one shared `MIRROR_SECRET` (HMAC) for all four
nodes, so any node that held it, or anyone who ever read it (rcon can print it,
see `docs/rcon-over-wireguard.md`), could forge ANY node: a fake `PASS` that
switches every server's map, fake chat, fake players. Now each node signs with
its OWN Ed25519 key (`RSM2` datagrams) and verifies a peer against the public
key configured for the tag that peer claims. A compromised node can speak only
as itself.

The private key lives in the node's `.env` (`MIRROR_SIGN_KEY`) and reaches the
engine through its process **environment**, never a cvar, so `rcon` cannot read it.

## Variables

| Variable | Where | Meaning |
|---|---|---|
| `MIRROR_SIGN_KEY` | this node's `.env` only (0600) | 64 hex Ed25519 seed. **Warfork nodes use `WF_MIRROR_SIGN_KEY`** (the compose maps it), because Warsow and Warfork on one box share a root `.env` but are separate mesh nodes |
| `MIRROR_PEER_KEYS` | every node | `TAG=<64 hex pubkey>,TAG=<...>` for the OTHER nodes (public) |
| `MIRROR_ACCEPT_LEGACY=1` | rollout only | also accept old shared-secret datagrams |
| `MIRROR_SEND_LEGACY=1` | rollout only | also send an old-format copy (needs `MIRROR_SECRET`) |

With keys set and `ACCEPT_LEGACY` off, shared-secret and unauthenticated
datagrams are dropped. Legacy mode logs `ROLLOUT MODE: shared-secret forgery
still possible` at boot so it cannot be left on unnoticed.

## Tags in this mesh

Warsow and Warfork nodes each have their own `MIRROR_TAG` (`EU-WS`, `US-WS`,
`EU-WF`, `US-WF`; check `.env` on each box). The tag in the key list must match
the `MIRROR_TAG` the node sends.

## Steps

1. **Generate** one key per node, on any trusted machine:
   ```
   for t in EU-WS US-WS EU-WF US-WF; do scripts/mirror-keygen.sh $t; done
   ```
   Keep each `MIRROR_SIGN_KEY=` line for that node only. Collect the four
   `PUBLIC TAG=...` values into one `MIRROR_PEER_KEYS` string. A node's own tag
   in the list is ignored, so the same string can go on all four boxes.
2. **Stage 1: dual stack.** On every box add to `.env`:
   ```
   MIRROR_SIGN_KEY=<this node's seed>
   MIRROR_PEER_KEYS=EU-WS=...,US-WS=...,EU-WF=...,US-WF=...
   MIRROR_ACCEPT_LEGACY=1
   MIRROR_SEND_LEGACY=1
   ```
   (keep `MIRROR_SECRET`). Deploy the new image to a node, recreate. Nodes can be
   done one at a time in any order: an upgraded node sends both formats and
   accepts both, an old node keeps hearing the legacy copy.
3. **Verify** on each node: `docker logs <game> | grep rs_mirror` shows
   `Ed25519 signing ON (3 peer key(s))` and the stats line lists every other
   tag under `heard=[...]`. Use `/servers` or `/who` in game to see peers.
4. **Stage 2: signed only.** When all four are on the new image and hear each
   other, on every box set `MIRROR_ACCEPT_LEGACY=0` and `MIRROR_SEND_LEGACY=0`
   (or delete both lines) and **delete `MIRROR_SECRET`**. Recreate each game
   container. Re-check `heard=[...]`.
5. **Rotate the old secret out of everything**: it was exposed over rcon, so
   removing it from `.env` is the point. Nothing should still hold it.

## Rollback

Stage 1 is safe to leave indefinitely (legacy still works). If a node will not
hear the others after Stage 2, put `MIRROR_ACCEPT_LEGACY=1`, `MIRROR_SEND_LEGACY=1`
and the `MIRROR_SECRET` back on all nodes and recreate; nothing else changes.

## Known limits

- Signatures prove WHO sent a datagram, not that it is fresh: a datagram can be
  replayed inside the 60 s timestamp window. Events carry a per-peer sequence
  window that drops replays while a receiver stays up; a receiver restart
  re-opens at most one minute. The mesh is still unencrypted, so positions and
  chat are visible to a path observer (they were before).
- A revoked/stolen node key is removed by editing `MIRROR_PEER_KEYS` on the
  other nodes and recreating them.

## Test

`e2e/mirror_ed25519_test.cpp` links the real module and proves: own-key accepted;
node A's key signing as node B rejected; an unknown key, an unlisted tag, a
tampered body, a stale timestamp and a truncated signature all rejected; shared-
secret datagrams rejected once keys exist and accepted again only in rollout mode.
