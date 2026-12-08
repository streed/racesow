# Security audit, December 2026: what was fixed and what is planned

Fixed in code (this change set) — see `git diff`. Planned (needs a deploy plan,
a decision, or a coordinated 4-node rollout) — below.

## Fixed

| # | Fix | Where |
|---|-----|-------|
| F1 | Public DB dump excludes draft tournaments, their map pools, hidden/inactive achievements and their awards | `backup/backup.sh` |
| F2 | rcon goes to `server.rcon_address` (WireGuard); firewall refuses the verb from anywhere else | `web/rcon` callers, migration `20261208…`, `scripts/rcon-firewall.sh`, `docs/rcon-over-wireguard.md` |
| F3 | Map names from pk3s are allow-listed at the scanner and again at every `map <name>` execute | `server/mapscan-lib.sh`, `hrace.as`, `meshvote.as` |
| F5 | Per-network (IP-only) quota beside the per-identity one: `MAPGEN_DAILY_PER_NETWORK` (default 3) | `mapgen-identity.js`, `db.js`, `server.js` |
| F6 | `numSides` and total clip work capped; inflate has `maxOutputLength` | `web/bsp.js`, `random-deck.js` |
| F7 | Malformed cookie no longer throws | `web/server.js` `parseCookies` |
| F9 | A chat line starting `~RSACT~` is defused before it is mirrored | `g_rs_mirror.cpp` |
| F10 | Ingest watcher copies with `dd iflag=nofollow` into a root-owned dir, works on the copy, re-validates the relpath, `rsync --no-links` | `scripts/ingest-demos.sh` |
| F11 | `q` capped at 64; keys over 300 chars are not cached; login/password hashing is async | `db.js`, `cache.js`, `server.js` |
| F13 | fetch-maps: `--proto`, `--max-filesize`; API curl restricts redirect protocols; warfork+server entrypoints refuse `"`/newline in cfg-bound values; `fullmatch` in spec.py | various |

**Before deploy:** run `server/test/boot-test.sh` on a freshly built Warsow
image first, then Warfork (AngelScript compiles at boot, and Warsow is the
stricter one). Two AngelScript files and one C++ file changed.

## Planned

### F2 rollout order (do this first)
1. Deploy the web change (migration adds `server.rcon_address`).
2. `node admin.js rcon-address <US id> 10.66.0.2:44400`; check `/admin/servers`
   console works against US.
3. On US (and any other remote game box): `sudo scripts/rcon-firewall.sh` and
   enable `systemd/racesow-rcon-firewall.service`. Test from a non-tunnel host:
   no `Bad rcon_password` reply may come back.
4. Rotate the US `RCON_PASSWORD`, `INGEST_TOKEN` and `MIRROR_SECRET` (the last
   on all four nodes in the same window — see F8).

### F4: game container vs Redis/Postgres
Too coupled to change blind (EU stack, US agent stack, Warfork, TV, and
`scripts/lib/common.sh`'s `racesow_default` assumption). Plan:
1. Root compose: add `networks: ingest: {name: racesow_ingest}`; give `web`
   `networks: [default, ingest]` (list `default` explicitly or it is dropped).
2. `server/docker-compose.yml`, `docker-compose.warfork.yml`, `docker-compose.tv.yml`:
   replace the external `racesow_default` with external `racesow_ingest`.
   `INGEST_URL=http://web:8080/api/ingest` keeps resolving.
3. Agent compose (US): its own redis/postgres, if any, stay on its default net.
4. Redis `requirepass` from `.env`; update `REDIS_URL` for every service that
   reads it (`grep -rn REDIS_URL`), including the heatmaps/mapgen sidecars.
5. Game container: `security_opt: [no-new-privileges:true]`; try `cap_drop: [ALL]`
   and `read_only: true` with tmpfs for what the boot test shows it writes.
Verify: `docker exec racesow-warsow-1 sh -c 'getent hosts redis'` must fail.

### F8: per-peer mesh keys
Today one `MIRROR_SECRET` signs every datagram, so any node's key (or a leaked
key, see F2) forges any node. Deriving per-peer keys from a shared secret does
NOT fix this: every node still holds the master. The real fix is **per-node
signing keys**: each node signs with its own Ed25519 private key and holds only
the other nodes' PUBLIC keys (libsodium or OpenSSL; HMAC is already linked from
the same library). Rollout is a wire-format change: accept both signature kinds
for one release (`MIRROR_ACCEPT_LEGACY=1`), flip all four nodes, then remove.
Cheap interim hardening (no protocol change): clamp `durSec` in `meshvote.as`,
make an empty secret with peers a hard error, add a nonce/seq to PASS to stop
the ±60 s replay.

### F12: mesh vote threshold; Docker vs ufw
- Quiet-network 2-connection vote: needs distinct-IP counting in AngelScript.
  Accepted risk (cooldown 30 s, a vote only picks an installed map). Revisit if abused.
- Published ports bypass ufw. Either `DOCKER-USER` rules (the same chain the
  rcon firewall uses) or bind the mirror port to the tunnel address.

### Decisions for you
- **Moderators and tournaments: DECIDED, admin-only.** All nine `/admin/tournaments*` routes use `requireAdmin`, the nav link is hidden from moderators, and `admin.test.js` asserts 403 on each.
- **Player identity is a nickname** (the matchmaking login is dead). DECIDED: trust-based; winners message the owner, who confirms by hand.
- **Pin the build:** commit SHAs and checksums for the engine/AngelScript
  clones in `server/Dockerfile` and `warfork/Dockerfile`; EOL Ubuntu 18.04 base.
