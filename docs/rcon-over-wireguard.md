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
   It drops any connectionless datagram (`ff ff ff ff ...`) on the game ports
   that contains the bytes `rcon`, unless it comes from an allowed source.
   Defaults: `PORTS="44400 44410"` (Warsow + Warfork), `ALLOW="10.66.0.1"`,
   `ALLOW6=""`, `IPV6=auto` (skipped with a warning if `ip6tables` is missing).
   Override via env or a systemd drop-in (`Environment=ALLOW="..."`). The chain
   `RACESOW-RCON` is jumped to from `DOCKER-USER` (NAT-forwarded published
   ports) and `INPUT` (docker-proxy path, v6) in both families.
   The match is deliberately wider than `rcon `: the engine skips whitespace and
   control bytes, `/* */` comments and quotes before the verb, so
   `" rcon"`, `"\trcon"`, `/*x*/rcon`, `"rcon"` all execute. A `connect `
   packet is exempted by its exact prefix so players named `rconman` can join.
   Uppercase `RCON` is never executed by the engine (case-sensitive), so it is
   not matched. On IPv6, game-port UDP carrying extension headers is dropped
   (game traffic never uses them), so the payload is always at a fixed offset.

   **Same-box senders are dropped too.** Anything not in `ALLOW` is refused,
   including the EU web container sending rcon to the EU game server through
   the host's public address (it arrives from a docker bridge address). Before
   enabling, check how the same-box admin console reaches the local game
   server, add that source (docker bridge subnet or the web container's
   network, e.g. `ALLOW="10.66.0.1 172.18.0.0/16"`) and **test the admin
   console after applying**. Loopback is not implicitly allowed. Also note the
   rules match the published port; if `SV_PORT` differs from the container port
   in a compose file, set `PORTS` to the port the rules will actually see.

   Verify from a box that is NOT on the tunnel (each must produce **no**
   `Bad rcon_password.` reply, i.e. dropped, not answered):
   ```
   printf '\377\377\377\377rcon wrong x\n'     | nc -u -w2 us.east.racesow.org 44400
   printf '\377\377\377\377 rcon wrong x\n'    | nc -u -w2 us.east.racesow.org 44400   # leading space
   printf '\377\377\377\377\trcon wrong x\n'   | nc -u -w2 us.east.racesow.org 44400   # leading tab
   printf '\377\377\377\377rcon\twrong x\n'    | nc -u -w2 us.east.racesow.org 44400   # tab after verb
   ```
   and that `getstatus` still gets an answer.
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

## STOPGAP: pattern filtering is not the fix

The firewall rule is a **stopgap**. It pattern-matches a cleartext protocol
against a parser (the engine's tokenizer) it does not share, so it can only be
as good as our model of that parser; a quirk we have not modelled, a path that
bypasses `DOCKER-USER`/`INPUT`, or a port mismatch reopens the hole. It also
cannot tell a legitimate same-box sender from an attacker except by source IP.

The real fix is **engine-side**: an rcon source allow-list checked in
`SV_RemoteCommand` before the password compare, e.g. a cvar like
`rs_rcon_allow` listing CIDRs, defaulting to loopback + the WireGuard peer,
where an empty list means refuse all remote rcon (or, alternatively, bind rcon
handling to the tunnel interface). Then the password is never even compared for
an outside source, and no filter has to guess at tokenizer behaviour.
**That engine patch is NOT part of this change.**
