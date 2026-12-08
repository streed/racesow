# rcon without the plaintext password on the internet

**Problem.** Quake-style rcon is one cleartext, replayable UDP datagram
(`\xff\xff\xff\xff rcon <password> <cmd>`). The EU web app drives the US game
server's rcon (admin console, restart, broadcast, maintenance). If that goes
to the public address, anyone on the path captures the password once and owns
the server: `rcon rs_api_token`, `rcon set rs_api_url ...`, `rcon quit`, ...

**Fix, in three layers** (do all three):

1. **Send it over WireGuard.** The web app uses `server.rcon_address` for rcon
   and keeps `server.address` for the public live poller.
   ```
   # on EU, in the web container (or via the admin CLI wrapper you use):
   node admin.js rcon-address <US server id> 10.66.0.2:44400
   ```
   Leave it unset for a game server on the same box as the web app.
2. **Make the public side refuse the verb.** On every game box:
   ```
   sudo scripts/rcon-firewall.sh                  # allows 10.66.0.1 only
   sudo systemctl enable --now racesow-rcon-firewall   # re-applies after Docker restarts
   ```
   It drops datagrams carrying `rcon ` on the game port unless they come from
   the tunnel peer. Players, `getstatus` and `getinfo` are unaffected.
   Verify from a box that is NOT on the tunnel:
   `printf '\377\377\377\377rcon wrong x\n' | nc -u -w2 us.east.racesow.org 44400`
   must produce **no** `Bad rcon_password.` reply (dropped, not answered).
3. **Rotate.** The US rcon password (and, since rcon can read them,
   `INGEST_TOKEN` and `MIRROR_SECRET`) crossed the public internet in the past
   if the address was public. Rotate after steps 1-2 are live:
   `node admin.js rcon <id> <new>`, then update `RCON_PASSWORD` in the box's
   `.env`, restart the game container, and re-enrol the token / rotate the
   mirror secret on all four nodes together.

**Not fixable by a cvar flag:** a holder of rcon can read any cvar
(`rs_api_token`, `rs_mirror_secret`), and has `exec`/`set` anyway; rcon *is*
root on that server. So the defence is the channel and the source filter above,
not hiding individual cvars.

`scripts/pre-deploy-notify.sh` also sends rcon: point `TARGETS` at the tunnel
address for the US box (`10.66.0.2:44400`).

**How to check which servers are exposed today** (read-only):
`SELECT id, name, address, rcon_address, rcon_password IS NOT NULL AS rcon FROM server;`
Any row with `rcon` true, a public `address` and no `rcon_address` is sending
the password in clear to a remote host (a same-box server is fine).
