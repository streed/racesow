#!/bin/sh
# Contract test for entrypoint.sh: environment variables must land in the
# generated env.cfg (rs_api_* included) and the launch arguments must exec
# server.cfg then env.cfg before +map. Runs the real entrypoint against a
# sandbox WARSOW_DIR with a fake wsw_server binary that records its argv.
#
#   sh server/test/entrypoint.test.sh
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
ENTRYPOINT="${HERE}/../entrypoint.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT INT TERM

fail() { echo "FAIL: $*" >&2; exit 1; }

sandbox() {
    # Fresh fake Warsow install; returns its path on stdout.
    box="${TMP}/warsow-$1"
    mkdir -p "${box}/racemod/configs/server" "${box}/basewsw"
    cat > "${box}/wsw_server.x86_64" <<EOF
#!/bin/sh
printf '%s\n' "\$@" > "${box}/launch-args.txt"
env | grep 'MIRROR_' > "${box}/launch-env.txt" || true
exit 0
EOF
    chmod +x "${box}/wsw_server.x86_64"
    echo "${box}"
}

run_entrypoint() {
    # First loop iteration launches the fake server, which exits immediately;
    # kill the restart loop during its 5s sleep. timeout's 124 is expected.
    box="$1"; shift
    env -i PATH="${PATH}" HOME="${HOME}" WARSOW_DIR="${box}" "$@" \
        timeout 3 sh "${ENTRYPOINT}" > "${box}/entrypoint.log" 2>&1 || true
    [ -f "${box}/launch-args.txt" ] || {
        cat "${box}/entrypoint.log" >&2
        fail "fake wsw_server was never launched"
    }
}

# --- Case 1: full stats reporting configuration ------------------------------
BOX="$(sandbox full)"
run_entrypoint "${BOX}" \
    SV_HOSTNAME="Test Race Server" \
    INGEST_URL="http://web:8080/api/ingest" \
    INGEST_TOKEN="sekrit-token" \
    VERSION_NAME="wsw 2.1-test" \
    RCON_PASSWORD="rc0n"

CFG="${BOX}/racemod/configs/server/env.cfg"
[ -f "${CFG}" ] || fail "env.cfg was not generated"

grep -qx 'set rs_api_url "http://web:8080/api/ingest"' "${CFG}" || fail "rs_api_url missing from env.cfg"
grep -qx 'set rs_api_token "sekrit-token"'             "${CFG}" || fail "rs_api_token missing from env.cfg"
grep -qx 'set rs_api_version "wsw 2.1-test"'           "${CFG}" || fail "rs_api_version missing from env.cfg"
grep -qx 'set rs_api_mapsync_url "http://web:8080/api/game/map-sync"' "${CFG}" || fail "rs_api_mapsync_url missing from env.cfg"
grep -qx 'set sv_hostname "Test Race Server"'          "${CFG}" || fail "sv_hostname missing from env.cfg"
grep -qx 'set rcon_password "rc0n"'                    "${CFG}" || fail "rcon_password missing from env.cfg"

ARGS="${BOX}/launch-args.txt"
# server.cfg must exec before env.cfg so environment values win overlaps.
srv_line="$(grep -n '^configs/server/server.cfg$' "${ARGS}" | cut -d: -f1)"
env_line="$(grep -n '^configs/server/env.cfg$' "${ARGS}" | cut -d: -f1)"
[ -n "${srv_line}" ] || fail "+exec server.cfg not in launch args"
[ -n "${env_line}" ] || fail "+exec env.cfg not in launch args"
[ "${srv_line}" -lt "${env_line}" ] || fail "env.cfg must exec after server.cfg"
# +map comes last, after both execs.
map_line="$(grep -n '^+map$' "${ARGS}" | cut -d: -f1)"
[ -n "${map_line}" ] && [ "${env_line}" -lt "${map_line}" ] || fail "+map must come after +exec env.cfg"
# Secrets stay out of argv (visible in `ps`): only env.cfg carries them.
grep -q 'sekrit-token' "${ARGS}" && fail "ingest token leaked onto the command line"
grep -q 'rc0n' "${ARGS}" && fail "rcon password leaked onto the command line"

# The racelog/topscores dirs the mod writes to are pre-created.
[ -f "${BOX}/racemod/racelog/events.log" ] || fail "racelog/events.log not pre-created"
[ -d "${BOX}/racemod/topscores/race" ]     || fail "topscores/race not pre-created"

# --- Case 2: no INGEST_URL -> no rs_api_* cvars at all ------------------------
BOX2="$(sandbox plain)"
run_entrypoint "${BOX2}"
CFG2="${BOX2}/racemod/configs/server/env.cfg"
[ -f "${CFG2}" ] || fail "env.cfg was not generated (plain case)"
grep -q 'rs_api' "${CFG2}" && fail "rs_api_* must be absent when INGEST_URL is unset"
grep -q 'rs_mirror' "${CFG2}" && fail "rs_mirror_* must be absent when MIRROR_PEERS is unset"

# --- Case 3: mesh configuration -> rs_mirror_* cvars in env.cfg ---------------
BOX3="$(sandbox mesh)"
run_entrypoint "${BOX3}" \
    MIRROR_TAG="EU" \
    MIRROR_PORT="44450" \
    MIRROR_PEERS="us.example.com:44450 au.example.com:44450" \
    MIRROR_SECRET="deadbeefcafe"

CFG3="${BOX3}/racemod/configs/server/env.cfg"
grep -qx 'set rs_mirror_tag "EU"'                                        "${CFG3}" || fail "rs_mirror_tag missing"
grep -qx 'set rs_mirror_port "44450"'                                    "${CFG3}" || fail "rs_mirror_port missing"
grep -qx 'set rs_mirror_peers "us.example.com:44450 au.example.com:44450"' "${CFG3}" || fail "rs_mirror_peers missing"
grep -qx 'set rs_mirror_secret "deadbeefcafe"'                           "${CFG3}" || fail "rs_mirror_secret missing"
# Secret must not leak onto the command line (visible in `ps`).
grep -q 'deadbeefcafe' "${BOX3}/launch-args.txt" && fail "mirror secret leaked onto the command line"

# --- Case 4: MIRROR_PEERS but no MIRROR_TAG -> mirroring stays off ------------
BOX4="$(sandbox mesh-notag)"
run_entrypoint "${BOX4}" MIRROR_PEERS="peer:44450"
grep -q 'rs_mirror' "${BOX4}/racemod/configs/server/env.cfg" && fail "mirroring must stay off without MIRROR_TAG"

# --- Case 5: injection char in a MIRROR_* value -> refuse to start ------------
# A '"'/';'/newline would escape the generated `set rs_mirror_* "..."` line, so
# the entrypoint must abort (the fake server must never launch).
BOX5="$(sandbox mesh-inject)"
box5="${BOX5}"
env -i PATH="${PATH}" HOME="${HOME}" WARSOW_DIR="${box5}" \
    MIRROR_TAG="EU" MIRROR_PEERS="peer:44450" MIRROR_SECRET='pw;quit' \
    timeout 3 sh "${ENTRYPOINT}" > "${box5}/entrypoint.log" 2>&1 || true
[ -f "${box5}/launch-args.txt" ] && fail "entrypoint launched despite an injection char in MIRROR_SECRET"
grep -qi 'ERROR' "${box5}/entrypoint.log" || fail "expected an error message for the injection char"

# --- Case 5b: per-node Ed25519 mesh identity ----------------------------------
# A malformed key, or a private key with no peer keys to verify anyone, must stop
# the boot; a good key must reach the engine's ENVIRONMENT and never env.cfg
# (a cvar is readable over rcon, the private key must not be).
SEED="$(printf 'a1%.0s' $(seq 1 32))"
PUB="$(printf 'b2%.0s' $(seq 1 32))"
for bad in "SHORT" "$(printf 'zz%.0s' $(seq 1 32))"; do
    BOXk="$(sandbox badkey)"
    env -i PATH="${PATH}" HOME="${HOME}" WARSOW_DIR="${BOXk}" \
        MIRROR_TAG="EU" MIRROR_PEERS="peer:44450" MIRROR_SIGN_KEY="${bad}" MIRROR_PEER_KEYS="US=${PUB}" \
        timeout 3 sh "${ENTRYPOINT}" > "${BOXk}/entrypoint.log" 2>&1 || true
    [ -f "${BOXk}/launch-args.txt" ] && fail "entrypoint launched with a malformed MIRROR_SIGN_KEY"
    grep -qi 'MIRROR_SIGN_KEY must be' "${BOXk}/entrypoint.log" || fail "expected a MIRROR_SIGN_KEY error"
done
BOXn="$(sandbox nopeerkeys)"
env -i PATH="${PATH}" HOME="${HOME}" WARSOW_DIR="${BOXn}" \
    MIRROR_TAG="EU" MIRROR_PEERS="peer:44450" MIRROR_SIGN_KEY="${SEED}" \
    timeout 3 sh "${ENTRYPOINT}" > "${BOXn}/entrypoint.log" 2>&1 || true
[ -f "${BOXn}/launch-args.txt" ] && fail "entrypoint launched with a sign key and no peer keys"
BOXg="$(sandbox goodkey)"
env -i PATH="${PATH}" HOME="${HOME}" WARSOW_DIR="${BOXg}" \
    MIRROR_TAG="EU" MIRROR_PEERS="peer:44450" MIRROR_SIGN_KEY="${SEED}" MIRROR_PEER_KEYS="US=${PUB}" \
    timeout 5 sh "${ENTRYPOINT}" > "${BOXg}/entrypoint.log" 2>&1 || true
[ -f "${BOXg}/launch-args.txt" ] || fail "entrypoint did not launch with a valid sign key"
grep -q "^RS_MIRROR_SIGN_KEY=${SEED}\$" "${BOXg}/launch-env.txt" || fail "private key must reach the engine's environment"
grep -q "^RS_MIRROR_PEER_KEYS=US=${PUB}\$" "${BOXg}/launch-env.txt" || fail "peer keys must reach the engine's environment"
grep -q "${SEED}" "${BOXg}/racemod/configs/server/env.cfg" && fail "the private key leaked into env.cfg (rcon-readable)"
grep -q "^MIRROR_SIGN_KEY=" "${BOXg}/launch-env.txt" && fail "unprefixed MIRROR_SIGN_KEY must not be left in the environment"


# --- Case 5c: mesh auth ladder + cfg-bound scalars: refuse, never launch -----
# expect_refuse <name> <log pattern> VAR=value...  (the fake server must not start)
expect_refuse() {
    _n="$1"; _pat="$2"; shift 2
    _b="$(sandbox "${_n}")"
    env -i PATH="${PATH}" HOME="${HOME}" WARSOW_DIR="${_b}" "$@" \
        timeout 3 sh "${ENTRYPOINT}" > "${_b}/entrypoint.log" 2>&1 || true
    [ -f "${_b}/launch-args.txt" ] && fail "case ${_n}: entrypoint launched but must refuse"
    grep -q "${_pat}" "${_b}/entrypoint.log" || { cat "${_b}/entrypoint.log" >&2; fail "case ${_n}: expected '${_pat}' in the log"; }
    return 0
}
MESH="MIRROR_TAG=EU MIRROR_PEERS=peer:44450"
# legacy acceptance with no secret = unauthenticated source-IP trust
expect_refuse legacy-nosecret 'MIRROR_ACCEPT_LEGACY=1 with an empty MIRROR_SECRET' \
    ${MESH} MIRROR_SIGN_KEY="${SEED}" MIRROR_PEER_KEYS="US=${PUB}" MIRROR_ACCEPT_LEGACY=1
# malformed peer keys
H63="$(printf 'b2%.0s' $(seq 1 31))b"
expect_refuse pk-63hex   'MIRROR_PEER_KEYS entry is malformed' ${MESH} MIRROR_SIGN_KEY="${SEED}" MIRROR_PEER_KEYS="US=${H63}"
expect_refuse pk-nonhex  'MIRROR_PEER_KEYS entry is malformed' ${MESH} MIRROR_SIGN_KEY="${SEED}" MIRROR_PEER_KEYS="US=$(printf 'zz%.0s' $(seq 1 32))"
expect_refuse pk-noeq    'MIRROR_PEER_KEYS entry is malformed' ${MESH} MIRROR_SIGN_KEY="${SEED}" MIRROR_PEER_KEYS="US${PUB}"
expect_refuse pk-notag   'MIRROR_PEER_KEYS entry is malformed' ${MESH} MIRROR_SIGN_KEY="${SEED}" MIRROR_PEER_KEYS="=${PUB}"
expect_refuse pk-badtag  'MIRROR_PEER_KEYS entry is malformed' ${MESH} MIRROR_SIGN_KEY="${SEED}" MIRROR_PEER_KEYS="U;S=${PUB}"
expect_refuse pk-longtag 'MIRROR_PEER_KEYS entry is malformed' ${MESH} MIRROR_SIGN_KEY="${SEED}" MIRROR_PEER_KEYS="abcdefghijklmnopq=${PUB}"
expect_refuse pk-trailing 'MIRROR_PEER_KEYS ends with a comma' ${MESH} MIRROR_SIGN_KEY="${SEED}" MIRROR_PEER_KEYS="US=${PUB},"
expect_refuse pk-empty   'MIRROR_PEER_KEYS entry is malformed' ${MESH} MIRROR_SIGN_KEY="${SEED}" MIRROR_PEER_KEYS="US=${PUB},,AU=${PUB}"
expect_refuse pk-second-bad 'MIRROR_PEER_KEYS entry is malformed' ${MESH} MIRROR_SIGN_KEY="${SEED}" MIRROR_PEER_KEYS="US=${PUB},AU=${H63}"
# only our own tag listed: nobody else could be verified
expect_refuse pk-own-only 'no entry for any node other than this one' ${MESH} MIRROR_SIGN_KEY="${SEED}" MIRROR_PEER_KEYS="EU=${PUB}"
expect_refuse insecure-2 'MIRROR_INSECURE_LAN must be 0 or 1' ${MESH} MIRROR_INSECURE_LAN=2
expect_refuse insecure-yes 'MIRROR_INSECURE_LAN must be 0 or 1' MIRROR_INSECURE_LAN=yes
# cfg-bound scalars that used to be written unchecked
expect_refuse sc-maxclients 'SV_MAXCLIENTS must be' SV_MAXCLIENTS='16"
quit'
expect_refuse sc-maxclients2 'SV_MAXCLIENTS must be' SV_MAXCLIENTS='16;quit'
expect_refuse sc-public 'SV_PUBLIC must be' SV_PUBLIC='1";quit;"'
expect_refuse sc-rotation 'MAP_ROTATION must be' MAP_ROTATION='2 x'
expect_refuse sc-mapscan 'MAPSCAN_SECONDS must be' MAPSCAN_SECONDS='60";quit;"'
expect_refuse sc-gametype 'G_GAMETYPE may only contain' G_GAMETYPE='hrace";quit;"'
expect_refuse sc-hopgame 'HOP_GAME may only contain' HOP_GAME='warsow";quit;"'
expect_refuse sc-version 'VERSION_NAME contains a double quote' VERSION_NAME='wsw 2.1"
quit'
expect_refuse sc-uploads 'SV_UPLOADS_BASEURL contains a double quote' SV_UPLOADS_BASEURL='http://x/"'

# Valid peer keys (whitespace around entries tolerated, like the engine) start,
# and MIRROR_INSECURE_LAN reaches the engine environment only.
BOXv="$(sandbox pk-valid)"
env -i PATH="${PATH}" HOME="${HOME}" WARSOW_DIR="${BOXv}" \
    MIRROR_TAG="EU" MIRROR_PEERS="peer:44450" MIRROR_SIGN_KEY="${SEED}" \
    MIRROR_PEER_KEYS="US=${PUB}, AU-2=${PUB} ,EU=${PUB}" \
    timeout 5 sh "${ENTRYPOINT}" > "${BOXv}/entrypoint.log" 2>&1 || true
[ -f "${BOXv}/launch-args.txt" ] || { cat "${BOXv}/entrypoint.log" >&2; fail "valid peer keys must start"; }
grep -q '^RS_MIRROR_INSECURE_LAN=0$' "${BOXv}/launch-env.txt" || fail "RS_MIRROR_INSECURE_LAN must default to 0"
BOXi="$(sandbox insecure-1)"
env -i PATH="${PATH}" HOME="${HOME}" WARSOW_DIR="${BOXi}" \
    MIRROR_TAG="EU" MIRROR_PEERS="peer:44450" MIRROR_INSECURE_LAN=1 \
    timeout 5 sh "${ENTRYPOINT}" > "${BOXi}/entrypoint.log" 2>&1 || true
[ -f "${BOXi}/launch-args.txt" ] || fail "MIRROR_INSECURE_LAN=1 must start"
grep -q '^RS_MIRROR_INSECURE_LAN=1$' "${BOXi}/launch-env.txt" || fail "RS_MIRROR_INSECURE_LAN=1 must reach the engine environment"
grep -q 'MIRROR_INSECURE_LAN=1' "${BOXi}/entrypoint.log" || fail "the LAN-only warning must be printed"
grep -qi 'insecure' "${BOXi}/racemod/configs/server/env.cfg" && fail "the insecure flag must not be written to env.cfg"
# No secret and no flag: still starts (production behaviour unchanged) but warns.
BOXw="$(sandbox nosecret-warn)"
run_entrypoint "${BOXw}" MIRROR_TAG="EU" MIRROR_PEERS="peer:44450"
grep -q 'engine will refuse unauthenticated mesh traffic' "${BOXw}/entrypoint.log" || fail "an unauthenticated mesh must warn that mirroring is effectively off"


# --- Case 6: sv_defaultmap must never be the boot map ------------------------
# sv_defaultmap is the engine's last resort (SV_CheckDefaultMap), and the ONLY
# moment it is read is when the boot map failed to come up. Aiming it at the
# boot map therefore guarantees the fallback retries the map that just died.
# Verified against the real image: with sv_defaultmap == the boot map, a
# recoverable "Couldn't find map" boot became a server that never spawned a
# level at all; with a different map it recovered and the gametype initialised.
BOX6="$(sandbox defaultmap)"
# Give it a pool of three real "installed" maps so MAPLIST has a second entry.
mkdir -p "${TMP}/pk3/maps"
: > "${TMP}/pk3/maps/alpha.bsp"; : > "${TMP}/pk3/maps/bravo.bsp"; : > "${TMP}/pk3/maps/charlie.bsp"
( cd "${TMP}/pk3" && zip -qr "${BOX6}/basewsw/pool.pk3" maps ) 2>/dev/null || true
if [ -f "${BOX6}/basewsw/pool.pk3" ]; then
    printf '%s\n' alpha bravo charlie > "${BOX6}/racemod/mappool.txt"
    run_entrypoint "${BOX6}"
    CFG6="${BOX6}/racemod/configs/server/env.cfg"
    boot6="$(grep -c '^+map$' "${BOX6}/launch-args.txt" || true)"
    first6="$(grep -A1 '^+map$' "${BOX6}/launch-args.txt" | tail -1)"
    dflt6="$(sed -n 's/^set sv_defaultmap "\(.*\)"$/\1/p' "${CFG6}")"
    [ -n "${dflt6}" ] || fail "sv_defaultmap was not written to env.cfg"
    [ "${dflt6}" != "${first6}" ] || \
        fail "sv_defaultmap ('${dflt6}') must differ from the boot map ('${first6}')"
    grep -qx 'set sv_defaultmap "bravo"' "${CFG6}" || \
        fail "expected sv_defaultmap to be the SECOND pool entry, got '${dflt6}'"

    # A single-entry pool has no second map, so the line must be OMITTED rather
    # than aimed at the boot map — the engine's own default still works.
    BOX7="$(sandbox defaultmap-single)"
    cp "${BOX6}/basewsw/pool.pk3" "${BOX7}/basewsw/pool.pk3"
    printf '%s\n' alpha > "${BOX7}/racemod/mappool.txt"
    run_entrypoint "${BOX7}"
    grep -q 'sv_defaultmap' "${BOX7}/racemod/configs/server/env.cfg" && \
        fail "a single-map pool must not set sv_defaultmap (it would equal the boot map)"
else
    echo "SKIP: case 6 needs zip"
fi

# --- Case 7: the idle map cycle is never confined to g_maplist ---------------
# hrace/maprotate.as rotates an empty server over EVERY installed, non-blocked
# map. It honours rs_idle_pool as an operator override, so the entrypoint must
# not set that cvar: writing it would silently pin the cycle back to MAPLIST,
# which the engine's 1024-char command buffer truncates to ~90 names.
grep -q 'rs_idle_pool' "${CFG}"  && fail "rs_idle_pool must not be generated (it re-confines the idle map cycle)"
grep -q 'rs_idle_pool' "${CFG2}" && fail "rs_idle_pool must not be generated (plain case)"

# --- Case 8: the shared map store (docs/shared-maps.md) ----------------------
# The store goes to the engine as fs_cdpath: the live store when it answers,
# the local snapshot when it does not, nothing when neither exists. Its maps
# count as installed, and new packs are picked up by sv_mapscan.
cdpath_of() { grep -A1 '^fs_cdpath$' "$1/launch-args.txt" | tail -1; }
grep -qx 'set sv_mapscan "60"' "${CFG}" || fail "sv_mapscan (default 60) missing from env.cfg"
[ "$(cdpath_of "${BOX}")" = "" ] || fail "no store mounted must launch with an empty fs_cdpath"

BOX8="$(sandbox store)"
mkdir -p "${BOX8}/shared/racemod" "${BOX8}/shared-fallback/racemod"
: > "${BOX8}/shared/racemod/.racesow-map-store"
run_entrypoint "${BOX8}" MAPSCAN_SECONDS=15
[ "$(cdpath_of "${BOX8}")" = "${BOX8}/shared" ] || fail "a live store must be the fs_cdpath"
grep -qx 'set sv_mapscan "15"' "${BOX8}/racemod/configs/server/env.cfg" || fail "MAPSCAN_SECONDS not honoured"

# A mount that never came up is an empty directory: fall back to the snapshot.
BOX9="$(sandbox store-down)"
mkdir -p "${BOX9}/shared/racemod" "${BOX9}/shared-fallback/racemod"
: > "${BOX9}/shared-fallback/racemod/.racesow-map-store"
run_entrypoint "${BOX9}"
[ "$(cdpath_of "${BOX9}")" = "${BOX9}/shared-fallback" ] || fail "an unreachable store must fall back to the snapshot"
grep -q 'map store .* is unreachable; using the local snapshot' "${BOX9}/entrypoint.log" || \
    fail "falling back to the snapshot must be logged"

# Maps in the store are installed maps: the pool may name them.
if [ -f "${TMP}/pk3/maps/alpha.bsp" ] && command -v zip >/dev/null 2>&1; then
    BOX10="$(sandbox store-maps)"
    mkdir -p "${BOX10}/shared/racemod"
    ( cd "${TMP}/pk3" && zip -qr "${BOX10}/shared/racemod/storepool.pk3" maps ) 2>/dev/null
    printf '%s\n' bravo > "${BOX10}/racemod/mappool.txt"
    run_entrypoint "${BOX10}"
    [ "$(grep -A1 '^+map$' "${BOX10}/launch-args.txt" | tail -1)" = "bravo" ] || \
        fail "a map that exists only in the store must be bootable from the pool"
fi

# --- Case 9: the installed-map scan caches pack contents ---------------------
# server/mapscan-lib.sh, shared with the Warfork entrypoint. Reading the
# central directory of every pack is the expensive part of a boot: tens of
# seconds on local disk and over twenty minutes against the NFS map store. A
# pack is identified by size+name (they are never rewritten in place), so an
# unchanged pool must cost one directory listing and zero archive reads.
if [ -f "${TMP}/pk3/maps/alpha.bsp" ] && command -v zip >/dev/null 2>&1; then
    BOX11="$(sandbox scan-cache)"
    mkdir -p "${BOX11}/shared/racemod"
    ( cd "${TMP}/pk3" && zip -qr "${BOX11}/shared/racemod/storepool.pk3" maps ) 2>/dev/null
    run_entrypoint "${BOX11}"
    grep -q '>> map scan: 1 pack(s), 0 from cache, 1 read' "${BOX11}/entrypoint.log" || {
        grep '>> map scan' "${BOX11}/entrypoint.log" >&2 || true
        fail "the first boot must read the pack and say so"
    }
    [ -s "${BOX11}/racemod/racelog/.installed-maps.cache" ] || \
        fail "the pack cache must be written under racelog (a persisted mount)"
    run_entrypoint "${BOX11}"
    grep -q '>> map scan: 1 pack(s), 1 from cache, 0 read' "${BOX11}/entrypoint.log" || {
        grep '>> map scan' "${BOX11}/entrypoint.log" >&2 || true
        fail "an unchanged pool must be served entirely from the cache"
    }

    # --- Case 10: the snapshot warms the cache for the store -----------------
    # The cache is keyed on size+name, not path, so the identical pack read
    # from the local snapshot answers for the one in the NFS store. That is
    # what keeps a cold cache off the twenty-minute scan; only the packs added
    # since the last hourly sync are read over the wire.
    BOX12="$(sandbox scan-warm)"
    mkdir -p "${BOX12}/shared/racemod" "${BOX12}/shared-fallback/racemod"
    ( cd "${TMP}/pk3" && zip -qr "${TMP}/shared-pool.pk3" maps ) 2>/dev/null
    cp "${TMP}/shared-pool.pk3" "${BOX12}/shared-fallback/racemod/pool.pk3"
    cp "${TMP}/shared-pool.pk3" "${BOX12}/shared/racemod/pool.pk3"
    # ...plus one pack only the store has: a map added since the last sync.
    mkdir -p "${TMP}/pk3b/maps"; : > "${TMP}/pk3b/maps/delta.bsp"
    ( cd "${TMP}/pk3b" && zip -qr "${BOX12}/shared/racemod/fresh.pk3" maps ) 2>/dev/null
    run_entrypoint "${BOX12}"
    grep -q '>> map scan (warming the cache from .*shared-fallback/racemod): 1 pack(s), 0 from cache, 1 read' \
        "${BOX12}/entrypoint.log" || {
        grep '>> map scan' "${BOX12}/entrypoint.log" >&2 || true
        fail "the warming pass must read the snapshot's packs from local disk"
    }
    grep -q '>> map scan: 2 pack(s), 1 from cache, 1 read' "${BOX12}/entrypoint.log" || {
        grep '>> map scan' "${BOX12}/entrypoint.log" >&2 || true
        fail "the store scan must reuse the warmed cache and read only what is new"
    }
    printf '%s\n' delta > "${BOX12}/racemod/mappool.txt"
    run_entrypoint "${BOX12}"
    [ "$(grep -A1 '^+map$' "${BOX12}/launch-args.txt" | tail -1)" = "delta" ] || \
        fail "a store-only map must be installed and bootable"
fi

# --- Case 11: a poisoned installed-map cache never reaches env.cfg -----------
# INSTALLED_CACHE is a writable file, and a cache HIT is copied verbatim, so the
# map-name allow-list has to run on the final output too. Each hostile word below
# is a would-be command injection into `set g_maplist "..."` / sv_defaultmap.
if [ -f "${TMP}/pk3/maps/alpha.bsp" ] && command -v zip >/dev/null 2>&1; then
    BOX13="$(sandbox poisoned-cache)"
    mkdir -p "${BOX13}/shared/racemod"
    ( cd "${TMP}/pk3" && zip -qr "${BOX13}/shared/racemod/storepool.pk3" maps ) 2>/dev/null
    run_entrypoint "${BOX13}"
    printf '1\tstorepool.pk3\talpha x";quit;" ev;il $(id) ..x -bad bravo `id` charlie\n' \
        > "${BOX13}/racemod/racelog/.installed-maps.cache"
    rm -f "${BOX13}/launch-args.txt"
    run_entrypoint "${BOX13}"
    grep -q '>> map scan: 1 pack(s), 1 from cache, 0 read' "${BOX13}/entrypoint.log" || fail "poisoned-cache case did not hit the cache"
    CFG13="${BOX13}/racemod/configs/server/env.cfg"
    grep -q 'quit' "${CFG13}" && { cat "${CFG13}" >&2; fail "a poisoned cache line reached env.cfg"; }
    grep -E '^set (g_maplist|sv_defaultmap) ' "${CFG13}" | grep -qE '[;$]|\.\.|"[^" ]*"[^"]*"' && \
        fail "hostile map name in g_maplist/sv_defaultmap"
    grep -qx 'set g_maplist "alpha bravo`id` charlie"' "${CFG13}" && fail "backtick map name must not survive"
    grep -q '^set g_maplist "alpha' "${CFG13}" || fail "legit cached maps must still be listed"
fi

echo "OK: entrypoint contract tests passed"
