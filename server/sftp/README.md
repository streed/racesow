# SFTP demo dropbox (US box)

A hardened, **key-only, chrooted** SFTP endpoint where trusted people drop
client-recorded race demos. It is an **isolated quarantine** — files land in
`server/sftp-uploads/demos/incoming/` and are *not* served or trusted until the
host-side watcher (`scripts/ingest-demos.sh`) AV-scans, parses
(`web/demo-meta.mjs`) and promotes them.

See the header of `../docker-compose.sftp.yml` for the full design rationale.

## First-time setup (on the US box, from the `server/` dir)

```sh
mkdir -p sftp/hostkeys sftp-uploads/demos/incoming
# Persistent host keys (so clients don't hit a MITM warning on every restart):
ssh-keygen -t ed25519 -f sftp/hostkeys/ssh_host_ed25519_key -N ''
ssh-keygen -t rsa -b 4096 -f sftp/hostkeys/ssh_host_rsa_key -N ''

docker compose -f docker-compose.sftp.yml up -d
sudo ufw allow 2222/tcp          # dedicated port, distinct from admin SSH (22)
```

`sftp-uploads/` and `sftp/hostkeys/` are gitignored (runtime data / private keys);
`sftp/keys/*.pub` and `sftp/users.conf` are committed (public).

## Add / remove an uploader

Uploaders authenticate with an SSH **public** key — passwords are disabled. Run
both scripts from a dev checkout (they drive the box over SSH); `sync-keys.sh`
needs your `~/.ssh/warsow` box key.

```sh
# mint credentials for someone (keypair + ready-to-send instruction sheet)
server/sftp/new-uploader.sh alice
server/sftp/sync-keys.sh                 # install on the box
git add server/sftp/keys/alice.pub       # the public half is tracked
```

`new-uploader.sh` writes the public half to `sftp/keys/alice.pub` and leaves the
private key + a `README.txt` for the uploader in `sftp/handouts/alice/`
(gitignored). Send that folder over a private channel, then delete it — we never
need the private key again.

```sh
# revoke: delete the .pub and sync (rsync --delete removes it on the box too)
rm server/sftp/keys/alice.pub
server/sftp/sync-keys.sh
```

To bring your own key instead of minting one, drop the `.pub` straight into
`sftp/keys/` and run `sync-keys.sh`.

All `*.pub` in `sftp/keys/` are appended to the shared `demos` jail's
`authorized_keys`. **This happens in atmoz's entrypoint on first run only**, so a
plain `up -d` (a no-op when nothing changed) or `restart` (the user already
exists) will *not* pick up a new key — the container must be recreated, which is
what `sync-keys.sh` does:

```sh
docker compose -f docker-compose.sftp.yml up -d --force-recreate
```

Host keys and `incoming/` are bind-mounted, so the server identity and any queued
uploads survive the recreate.

`admin.pub` is the bootstrap key — it is a copy of the `warsow` box-admin key, so
prefer per-person keys for actual uploaders and keep this one only as a fallback.

## Shared jail: limitations (finding I-3)

Every uploader key logs in as the same `demos` user, so all uploaders share one
`incoming/` directory. An uploader can **list, download, delete and overwrite
other uploaders' pending files** (and fill the directory). Impact: loss or
tampering of a demo during the pickup window, or a peek at someone's unsent
demo. Mitigations: the watcher picks files up within a couple of minutes, and
the model is a small set of trusted uploaders (the uploader handout says
plainly that the dropbox is shared). Uploaders cannot forward ports, get a
shell, or leave the chroot.

Hardening in place (`sftp/hooks/10-lock-authorized-keys.sh`, mounted at
`/etc/sftp.d/`, run by atmoz's entrypoint on **every** container start):

- every key in `authorized_keys` gets the `restrict` option (no port/agent/X11
  forwarding, no pty, no user-rc). `sshd_config` already says
  `AllowTcpForwarding no` + `ForceCommand internal-sftp`; this is defence in depth;
- `/home/demos/.ssh` and `authorized_keys` are made `root:root` 755/644.
  Without this, atmoz leaves `authorized_keys` owned by `demos` (0600) inside the
  chroot, so an uploader could overwrite it with `put` and drop `restrict` or add
  keys that persist until the next recreate. sshd StrictModes accepts root-owned
  files. The hook needs `+x` (it is committed executable).

Verify after a recreate: `docker exec racesow-sftp ls -l /home/demos/.ssh` shows
root-owned, and `docker exec racesow-sftp head -c 40 /home/demos/.ssh/authorized_keys`
starts with `restrict ssh-`.

Other operator notes:

- `ingest-demos.sh` reaps non-demo files left in `incoming/` and caps file size
  (`DEMO_MAX_BYTES`), so junk does not accumulate and one huge upload is rejected
  once it is seen. The atmoz image has **no per-user quota**, though: an uploader
  can still fill the disk between watcher passes. If that matters, put
  `sftp-uploads/` on a size-limited filesystem (a loop-mounted ext4/xfs image, or
  a dedicated quota-enabled volume) so a flood fails at the mount, not the box.
- Real isolation = **one jail per uploader**. atmoz only creates users and their
  mounts from `users.conf` and compose volumes, so per-user jails need, per
  uploader: a `name::UID:UID:incoming` line (next free UID >= 1501), a
  `./sftp/keys-name:/home/name/.ssh/keys:ro` mount holding only that key, and a
  `./sftp-uploads/name/incoming:/home/name/incoming` mount (create it owned by
  that UID). The watcher already globs `sftp-uploads/*/incoming`, so it needs no
  change. Not done automatically: it needs a compose edit per uploader, and
  existing uploaders use `User demos` in their ssh config, so they would break
  until they switch to `User <name>` and a new key mapping. Migration: add the
  new jail, move the person's key from `keys/` to `keys-<name>/`, send them the
  new username, then delete their old `.pub` from `keys/` once they have switched.

To give people **separate** jails instead of one shared account, add
`bob::1501:1501:incoming` lines to `users.conf` and matching
`./sftp/keys-bob:/home/bob/.ssh/keys` + `./sftp-uploads/bob:/home/bob/incoming`
volumes in the compose file.

## Uploading (client side)

```sh
sftp -P 2222 demos@us.east.racesow.org
sftp> put my_run.wdz20 incoming/
```

Only `.wdz20` (or `.wd`) race demos are useful — anything else is rejected by the
ingestion watcher. The demo's own metadata (map, runner, finish time) is what
attributes it, so the filename doesn't matter.

## Ingestion watcher (turns uploads into records)

`scripts/ingest-demos.sh` is the host-side half: every couple of minutes it
picks up settled `*.wdz20` files from the incoming dirs, ClamAV-scans them,
parses each with `web/demo-meta.mjs` (in a `node:20` container) to recover
`{map, runner, finish time}`, and POSTs a `wr_demo` pointer to the stats ingest —
the same attribution path the game module uses for server demos. Clean, parsed
demos are staged under `sftp-uploads/.promoted/<map>/` with a canonical
`<map>_<clean>_<MM-SS-mmm>.wdz20` name; unparseable ones go to `.rejected/`.

Install the timer on the US box (mirrors what `systemd/install.sh` does), from
the repo root:

```sh
for u in racesow-demo-ingest.service racesow-demo-ingest.timer; do
  sed "s#__RACESOW_DIR__#$PWD#g" "systemd/$u" | sudo tee "/etc/systemd/system/$u" >/dev/null
done
sudo systemctl daemon-reload
sudo systemctl enable --now racesow-demo-ingest.timer
sudo systemctl start racesow-demo-ingest        # process anything already waiting
journalctl -u racesow-demo-ingest -f            # or tail demo-ingest.log
```

Config (env / systemd `EnvironmentFile=.env`):

| var | default | meaning |
|-----|---------|---------|
| `INGEST_URL`, `INGEST_TOKEN` | from `.env` | stats ingest endpoint + this box's token (already set for the game) |
| `DEMO_INGEST_VERSION` | `client` | provenance tag stored on the demo row |
| `DEMO_DELIVER_DEST` | *(unset)* | rsync target for the served demos tree, e.g. `ubuntu@eu.frankfurt.racesow.org:racesow/server/demos/server`. **Unset ⇒ attribution still works, but the download link 404s until the file is delivered** (the site serves demos from one host via `DEMO_BASE_URL`). |
| `DEMO_MIN_AGE_SEC` | `20` | ignore files modified more recently than this (still uploading) |

Needs `clamav` (`apt install clamav clamav-freshclam`) for the AV gate — without
it the watcher logs a note and proceeds (demos from trusted uploaders).

## Hardening notes

- Key-only (no passwords), `ForceCommand internal-sftp`, per-user chroot, no
  shell, `no-new-privileges`. The jail can't see or touch the rest of the box.
- The port is internet-facing. If the uploaders' source IPs are stable, tighten
  UFW to them: `sudo ufw allow from <ip> to any port 2222 proto tcp` then
  `sudo ufw delete allow 2222/tcp`.
- Pin the image to a digest (`atmoz/sftp:alpine@sha256:...`) after the first pull
  for supply-chain stability.
