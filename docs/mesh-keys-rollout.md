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
| `RS_MIRROR_INSECURE_LAN=1` | game server process env | LAN/testing only: with no keys and no secret, accept unauthenticated (`-` mac) datagrams from resolved peer IPs. Source IPs are spoofable. Set `MIRROR_INSECURE_LAN=1` for the game container (the entrypoint exports it as `RS_MIRROR_INSECURE_LAN`) |
| `RS_MIRROR_PEER_IP_FILTER=1` | game server process env | optional: drop datagrams whose source IP is not a resolved peer address, before any signature check (cheap DoS filter). Default OFF, see below |

**Fails closed.** With any key variable set (`MIRROR_SIGN_KEY` /
`MIRROR_PEER_KEYS`), an `RSM1` (shared-secret) datagram is accepted only when
`MIRROR_ACCEPT_LEGACY=1` AND `MIRROR_SECRET` is non-empty AND its HMAC is valid.
Unauthenticated (`-` mac) datagrams are never accepted when keys are configured.
If keys are set but unusable (malformed sign key, or no peer key parses) the
node logs `rs_mirror: ERROR: mesh keys are configured but unusable ... FAILING
CLOSED` and does not fall back to anything weaker. (It used to fall back to a
spoofable source-IP allowlist.) A node with no keys, no secret and no
`RS_MIRROR_INSECURE_LAN=1` accepts nothing. Legacy mode logs `ROLLOUT MODE:
shared-secret forgery still possible` at boot so it cannot be left on unnoticed.

**`RS_MIRROR_PEER_IP_FILTER` is NOT recommended for this mesh as deployed.**
Warsow and Warfork on the same box reach each other through the box's public
address (hairpin through Docker's published port, where the source can appear as
the Docker bridge gateway), and NAT/tunnel paths can also make the source differ
from the resolved peer address. Enabling it there can silently partition the
mesh. Only enable it after checking `heard=[...]` on every node.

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
   (keep `MIRROR_SECRET` set on EVERY node for as long as `MIRROR_ACCEPT_LEGACY=1`:
   with an empty secret a legacy-accepting node now hears no legacy peers). Deploy the new image to a node, recreate. Nodes can be
   done one at a time in any order: an upgraded node sends both formats and
   accepts both, an old node keeps hearing the legacy copy.
3. **Verify** on each node: `docker logs <game> | grep rs_mirror` shows
   `Ed25519 signing ON (3 peer key(s))`, the worker's real-state line
   `rs_mirror: configured tag=EU-WS port=44450 peers=3 (auth: Ed25519 per-node keys)`
   (with legacy on: `... + legacy shared secret - ROLLOUT MODE`), and NO
   `FAILING CLOSED` line. The stats line lists every other
   tag under `heard=[...]`. Use `/servers` or `/who` in game to see peers.
4. **Stage 2: signed only.** When all four are on the new image and hear each
   other, in this order: (a) on EVERY box set `MIRROR_ACCEPT_LEGACY=0` and
   `MIRROR_SEND_LEGACY=0` (or delete both lines) and recreate each game
   container; (b) only then **delete `MIRROR_SECRET`** on every box and recreate
   again. Deleting the secret before legacy is off does not open a hole any more,
   it silences legacy peers. Re-check `heard=[...]` and the `configured` line.
5. **Rotate the old secret out of everything**: it was exposed over rcon, so
   removing it from `.env` is the point. Nothing should still hold it.

## Rollback

Stage 1 is safe to leave indefinitely (legacy still works). If a node will not
hear the others after Stage 2, put `MIRROR_ACCEPT_LEGACY=1`, `MIRROR_SEND_LEGACY=1`
and the `MIRROR_SECRET` back on all nodes and recreate; nothing else changes.

## Known limits

- Signatures prove WHO sent a datagram, not that it is fresh, so the receiver
  keeps a per-peer-tag anti-replay window on the header (`ts`, `seq`; 64-datagram
  sliding window, a sender restart is recognised by a newer timestamp). An exact
  replay of a captured datagram is dropped, for state and events. Remaining gap:
  right after a RECEIVER restart the first datagram seen from a tag seeds the
  window, so a captured datagram up to 60 s old can be accepted once if it
  arrives before the peer's first live one (live datagrams supersede it within
  ~100 ms). The mesh is still unencrypted, so positions and chat are visible to a
  path observer (they were before).
- A revoked/stolen node key is removed by editing `MIRROR_PEER_KEYS` on the
  other nodes and recreating them.

## Rolling-deploy compatibility

The wire format is unchanged: nodes on the new image interoperate with old nodes
in every configuration that authenticates (keys, or shared secret). The only
deliberate breaks: a node relying on no-secret/no-key IP-allowlist mode stops
accepting until `RS_MIRROR_INSECURE_LAN=1` is set; and a node with
`ACCEPT_LEGACY=1` but an empty secret, or with broken keys, no longer hears
legacy/unsigned peers.

## Test

`e2e/mirror_ed25519_test.cpp` links the real module and proves: own-key accepted;
node A's key signing as node B rejected; an unknown key, an unlisted tag, a
tampered body, a stale timestamp and a truncated signature all rejected; shared-
secret datagrams rejected once keys exist and accepted again only in rollout mode.
New cases cover: an exact replay dropped; fail-closed triggers A (keys +
`ACCEPT_LEGACY=1` + empty secret) and B (no peer key parses); the `RS_MIRROR_INSECURE_LAN` opt-in (and nothing
accepted without it); and the peer IP filter.
