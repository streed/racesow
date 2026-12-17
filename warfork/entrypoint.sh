#!/usr/bin/env bash
#
# Racesow Warfork server entrypoint. Mirrors the essential env->cvar wiring of
# ../server/entrypoint.sh (the Warsow one) so the SAME racemod gametype reports
# to the SAME stats API and joins the SAME cross-server mesh:
#   - INGEST_URL/INGEST_TOKEN/VERSION_NAME  -> rs_api_* (finish reporting, tagged)
#   - MIRROR_*                              -> rs_mirror_* (cross-game mesh)
# then launches wf_server on the `racesow` fs_game.
set -euo pipefail

WF_DIR=${WF_DIR:-/warfork}
FS_GAME=${FS_GAME:-racesow}
MOD_DIR="${WF_DIR}/${FS_GAME}"

# Bad-map crash recovery, shared verbatim with the Warsow tier
# (server/crashguard.sh). This tier needs it most: Warfork still runs upstream's
# fatal GClip_SetBrushModel, so an unloadable map in the ~4,250-pk3 mirror takes
# the server down where Warsow shrugs it off. Sourced before the console tap and
# the supervise loop, both of which call into it.
CRASHGUARD_SH="${CRASHGUARD_SH:-$(dirname "$0")/crashguard.sh}"
if [ -r "${CRASHGUARD_SH}" ]; then
    # shellcheck disable=SC1090
    . "${CRASHGUARD_SH}"
else
    echo ">> WARNING: ${CRASHGUARD_SH} not found; bad-map crash recovery is OFF" >&2
    CG_ENABLED=0
    cg_init()      { :; }
    cg_scan_line() { :; }
    cg_arm()       { :; }
    cg_verdict()   { :; }
    cg_sleep()     { sleep 5; }
    cg_pick_map()  { printf '%s' "$1"; }
fi

# The shared RS_Api* natives (server/enginepatches/g_rs_api.cpp) build their libc
# write paths from $WARSOW_DIR: the live top-scores cache the gametype re-reads
# for `top`, and the undelivered-report spool. That module is shared with the
# Warsow image (base = $WARSOW_DIR); on Warfork the engine base is $WF_DIR, so
# WARSOW_DIR must point at it or the native writes to a dead /warsow/... path the
# engine never reads back (breaks `top` and the live cross-server record refresh).
export WARSOW_DIR="${WF_DIR}"

SV_HOSTNAME=${SV_HOSTNAME:-Racesow Warfork}
SV_MAXCLIENTS=${SV_MAXCLIENTS:-16}
SV_PUBLIC=${SV_PUBLIC:-1}
SV_PORT=${SV_PORT:-44410}
SV_HTTP_PORT=${SV_HTTP_PORT:-44411}
G_GAMETYPE=${G_GAMETYPE:-hrace}          # our racemod gametype (hrace.gt), not stock `race`
MAP=${MAP:-wfrace1}                       # TODO: g_maplist rotation over the shared pool
RCON_PASSWORD=${RCON_PASSWORD:-}
INGEST_URL=${INGEST_URL:-}
INGEST_TOKEN=${INGEST_TOKEN:-}
VERSION_NAME=${VERSION_NAME:-wf 2.16}     # leaderboard tag; MUST be a wf tag or finishes mislabel as wsw
SV_UPLOADS_BASEURL=${SV_UPLOADS_BASEURL:-}
MIRROR_PEERS=${MIRROR_PEERS:-}
MIRROR_SECRET=${MIRROR_SECRET:-}
MIRROR_PORT=${MIRROR_PORT:-44451}
MIRROR_TAG=${MIRROR_TAG:-}
# In-game server hopping (hrace/serverhop.as): shared server list + this box's
# game (auto-derived from the -ws / -wf MIRROR_TAG suffix, so no per-box config).
HOP_SERVERS="${HOP_SERVERS:-eu-ws;Racesow EU Warsow;warsow;eu.frankfurt.racesow.org:44400|us-ws;Racesow US Warsow;warsow;us.east.racesow.org:44400|eu-wf;Racesow EU Warfork;warfork;eu.frankfurt.racesow.org:44410|us-wf;Racesow US Warfork;warfork;us.east.racesow.org:44410}"

# Per-node Ed25519 mesh identity (g_rs_mirror.cpp, "RSM2"). These go to the engine's
# ENVIRONMENT and are deliberately NOT written to env.cfg: a cvar is readable by
# anyone with rcon, the private key must not be.
#   MIRROR_SIGN_KEY      this node's 32-byte seed, 64 hex   (scripts/mirror-keygen.sh)
#   MIRROR_PEER_KEYS     "tag=<64 hex pubkey>,tag=<64 hex pubkey>,..." of the OTHER nodes
#   MIRROR_ACCEPT_LEGACY / MIRROR_SEND_LEGACY = 1   rolling upgrade only (see
#                        docs/mesh-keys-rollout.md); both off once every node signs.
_have_sign_key=0
if [ -n "${MIRROR_SIGN_KEY:-}" ]; then
    case "${MIRROR_SIGN_KEY}" in
        *[!0-9a-fA-F]* | '') bad=1 ;;
        *) [ "${#MIRROR_SIGN_KEY}" -eq 64 ] && bad=0 || bad=1 ;;
    esac
    if [ "${bad}" = 1 ]; then
        echo ">> ERROR: MIRROR_SIGN_KEY must be exactly 64 hex characters (scripts/mirror-keygen.sh)."
        exit 1
    fi
    if [ -z "${MIRROR_PEER_KEYS:-}" ]; then
        echo ">> ERROR: MIRROR_SIGN_KEY is set but MIRROR_PEER_KEYS is empty - nobody could be verified."
        exit 1
    fi
    # Legacy (RSM1) acceptance with no shared secret is the engine's unauthenticated
    # source-IP trust (UDP sources are spoofable) sitting next to a signing node:
    # a rollout flag must never open that door.
    if [ "${MIRROR_ACCEPT_LEGACY:-0}" = 1 ] && [ -z "${MIRROR_SECRET:-}" ]; then
        echo ">> ERROR: MIRROR_ACCEPT_LEGACY=1 with an empty MIRROR_SECRET would accept unauthenticated"
        echo ">>        source-IP-trusted mesh traffic. Set MIRROR_SECRET or drop MIRROR_ACCEPT_LEGACY."
        exit 1
    fi
    # MIRROR_PEER_KEYS: "tag=<64 hex>,tag=<64 hex>,...". The engine (g_rs_mirror.cpp
    # loadMeshKeys) SKIPS a malformed entry with only a stderr line, which leaves a
    # peer unverifiable (or the node with no peers at all) without any boot error.
    # Be stricter than the engine: every entry must parse. Whitespace around an
    # entry is tolerated (the engine splits on it too); an empty entry, a stray
    # trailing comma, a tag outside [A-Za-z0-9_-]{1,16} or a key that is not
    # exactly 64 hex are refused. At least one tag must differ from our own
    # (the engine skips our own tag), or nobody could ever be verified.
    _pkall="${MIRROR_PEER_KEYS#"${MIRROR_PEER_KEYS%%[![:space:]]*}"}"
    _pkall="${_pkall%"${_pkall##*[![:space:]]}"}"
    case "${_pkall}" in
        *,)
            echo ">> ERROR: MIRROR_PEER_KEYS ends with a comma (empty entry)."
            exit 1
            ;;
    esac
    _others=0
    _oldifs="${IFS}"; IFS=','; set -f
    for _pk in ${_pkall}; do
        _pk="${_pk#"${_pk%%[![:space:]]*}"}"
        _pk="${_pk%"${_pk##*[![:space:]]}"}"
        _pkbad=0
        case "${_pk}" in
            *=*) _pkt="${_pk%%=*}"; _pkh="${_pk#*=}" ;;
            *) _pkt=""; _pkh=""; _pkbad=1 ;;
        esac
        case "${_pkt}" in
            '' | *[!A-Za-z0-9_-]*) _pkbad=1 ;;
        esac
        [ "${#_pkt}" -le 16 ] || _pkbad=1
        case "${_pkh}" in
            '' | *[!0-9a-fA-F]*) _pkbad=1 ;;
        esac
        [ "${#_pkh}" -eq 64 ] || _pkbad=1
        if [ "${_pkbad}" = 1 ]; then
            IFS="${_oldifs}"; set +f
            echo ">> ERROR: MIRROR_PEER_KEYS entry is malformed (want tag=<64 hex>, tag of 1-16 chars"
            echo ">>        from A-Za-z0-9_-, no empty entries): '${_pkt}'"
            exit 1
        fi
        [ "${_pkt}" = "${MIRROR_TAG:-}" ] || _others=$((_others + 1))
    done
    IFS="${_oldifs}"; set +f
    if [ "${_others}" -eq 0 ]; then
        echo ">> ERROR: MIRROR_PEER_KEYS has no entry for any node other than this one"
        echo ">>        (MIRROR_TAG='${MIRROR_TAG:-}') - nobody could be verified."
        exit 1
    fi
    _have_sign_key=1
    export RS_MIRROR_SIGN_KEY="${MIRROR_SIGN_KEY}"
    export RS_MIRROR_PEER_KEYS="${MIRROR_PEER_KEYS}"
    export RS_MIRROR_ACCEPT_LEGACY="${MIRROR_ACCEPT_LEGACY:-0}"
    export RS_MIRROR_SEND_LEGACY="${MIRROR_SEND_LEGACY:-0}"
    echo ">> mesh: Ed25519 per-node signing enabled (legacy accept=${RS_MIRROR_ACCEPT_LEGACY} send=${RS_MIRROR_SEND_LEGACY})"
fi
unset MIRROR_SIGN_KEY

# Source-IP allowlist (no secret, no sign key) is spoofable, so the engine only runs it
# when RS_MIRROR_INSECURE_LAN=1. Environment only, like the keys: never in env.cfg.
# LAN/testing only - NEVER set it in a production compose file.
MIRROR_INSECURE_LAN="${MIRROR_INSECURE_LAN:-0}"
case "${MIRROR_INSECURE_LAN}" in
    0 | 1) ;;
    *)
        echo ">> ERROR: MIRROR_INSECURE_LAN must be 0 or 1 (got '${MIRROR_INSECURE_LAN}')."
        exit 1
        ;;
esac
export RS_MIRROR_INSECURE_LAN="${MIRROR_INSECURE_LAN}"

# Every value below is written into env.cfg as `set <cvar> "<value>"` and exec'd by
# the engine. A '"' or newline closes/ends the quoted token early, so whatever
# follows runs as its own console command (a stray `quit` bootloops the server).
# Refuse to start rather than emit a corrupt line. (';' is legal INSIDE quotes and
# HOP_SERVERS uses it as its field separator, so it is not rejected here.)
for _cv in SV_HOSTNAME RCON_PASSWORD INGEST_URL INGEST_TOKEN VERSION_NAME SV_UPLOADS_BASEURL HOP_SERVERS MIRROR_TAG MIRROR_PORT MIRROR_PEERS MIRROR_SECRET; do
    eval "_val=\${${_cv}:-}"
    case "${_val}" in
        *'"'* | *'
'*)
            echo ">> ERROR: ${_cv} contains a double quote or newline, which would break the"
            echo ">>        generated env.cfg line. Refusing to start."
            exit 1
            ;;
    esac
done
HOP_GAME="${HOP_GAME:-}"
if [ -z "${HOP_GAME}" ]; then
    case "${MIRROR_TAG}" in
        *-wf) HOP_GAME="warfork" ;;
        *-ws) HOP_GAME="warsow" ;;
    esac
fi
MAP_ROTATION=${MAP_ROTATION:-2}

# Scalar cvars written into env.cfg. A numeric one must BE a number (not "16\"; quit"),
# an identifier-like one must stay inside its charset. Refuse to start rather than
# emit a line that breaks out of its quotes (map names are vetted separately, below).
for _cv in SV_MAXCLIENTS SV_PUBLIC MAP_ROTATION; do
    eval "_val=\${${_cv}:-}"
    case "${_val}" in
        '' | *[!0-9]*)
            echo ">> ERROR: ${_cv} must be a non-negative integer (got '${_val}'). Refusing to start."
            exit 1
            ;;
    esac
done
for _cv in G_GAMETYPE HOP_GAME DEMO_EXT; do
    eval "_val=\${${_cv}:-}"
    case "${_val}" in
        *[!A-Za-z0-9_.-]*)
            echo ">> ERROR: ${_cv} may only contain letters, digits, '_', '.' and '-' (got '${_val}'). Refusing to start."
            exit 1
            ;;
    esac
done
[ -n "${G_GAMETYPE}" ] || { echo ">> ERROR: G_GAMETYPE is empty. Refusing to start."; exit 1; }

# Mesh with no secret and no sign key = the engine's source-IP allowlist, which it only
# runs under RS_MIRROR_INSECURE_LAN=1 (spoofable UDP sources: LAN/testing only).
if [ -n "${MIRROR_PEERS}" ] && [ -n "${MIRROR_TAG}" ] && [ -z "${MIRROR_SECRET}" ] && [ "${_have_sign_key}" != 1 ]; then
    if [ "${MIRROR_INSECURE_LAN}" = 1 ]; then
        echo ">> WARNING: MIRROR_PEERS is set, MIRROR_SECRET is empty and MIRROR_INSECURE_LAN=1."
        echo ">>          Mirroring will run in source-IP allowlist mode (no authentication)."
        echo ">>          This is safe only on a trusted/LAN network or in tests."
    else
        echo ">> WARNING: MIRROR_PEERS is set but MIRROR_SECRET is empty (and no MIRROR_SIGN_KEY)."
        echo ">>          The engine will refuse unauthenticated mesh traffic, so mirroring is"
        echo ">>          effectively OFF. Set MIRROR_SECRET (or per-node signing keys); the"
        echo ">>          source-IP allowlist (MIRROR_INSECURE_LAN=1) is for LAN/testing only."
    fi
fi

EXTRA_ARGS=${EXTRA_ARGS:-}

# --- Shared map pool ---------------------------------------------------------
# The engine only scans pk3s that live directly inside a game dir (basewf / the
# mod dir), so the read-only shared pool is handed over as an extra BASE path
# (fs_cdpath) and the engine scans ${MAP_STORE}/<fs_game>/ itself. That is what
# lets a rescan see a pack that appeared after boot: the old per-pack symlink
# mirror was built once at startup, so anything added later stayed invisible
# until the next restart. Zero-copy either way: no duplicate storage. Warfork
# loads both IBSP + FBSP Warsow map pk3s (verified). sv_pure 0 (server.cfg) so
# loose/symlinked paks load.
# Rescan the map pool this often while a map runs, so a pack added to the pool
# becomes votable with no restart (enginepatches/patch-mapscan.py, the same
# patch the Warsow image applies). 0 = only at startup.
MAPSCAN_SECONDS="${MAPSCAN_SECONDS:-60}"
case "${MAPSCAN_SECONDS}" in
    '' | *[!0-9]*) echo ">> ERROR: MAPSCAN_SECONDS must be a non-negative integer (got '${MAPSCAN_SECONDS}'). Refusing to start."; exit 1 ;;
esac
MAP_STORE="${MAP_STORE:-${WF_DIR}/shared}"
# The pool as the box presents it. On the box that owns the store this is local
# disk; on a box that reads the store over NFS it is the mount, and
# MAPS_FALLBACK is the hourly local snapshot (scripts/map-snapshot.sh) used
# whenever the mount does not answer. Same two directories, and the same
# store-or-snapshot rule, as the Warsow tier — docs/shared-maps.md.
MAPS_EXTRA="${MAPS_EXTRA:-${WF_DIR}/maps_extra}"
MAPS_FALLBACK="${MAPS_FALLBACK:-${WF_DIR}/maps_fallback}"
MAP_STORE_TIMEOUT="${MAP_STORE_TIMEOUT:-5}"  # seconds to wait on a sick mount

# "Answers" means that within MAP_STORE_TIMEOUT the directory shows the store's
# sentinel file or at least one pack. A dead `soft` NFS mount fails that check
# instead of hanging, and a mount that never came up leaves an empty directory,
# which fails it too — so a broken link sends the engine to the snapshot rather
# than to an empty map list.
pool_answers() {
    timeout "${MAP_STORE_TIMEOUT}" sh -c '
        d="$1"
        [ -e "$d/.racesow-map-store" ] && exit 0
        for pk in "$d"/*.pk3; do [ -e "$pk" ] && exit 0; done
        exit 1' _ "$1" 2>/dev/null
}
# Which copy the ENGINE reads: "auto" prefers the store, "snapshot" takes the
# local copy even when the store answers. See the same knob in
# server/entrypoint.sh for why a slow-link box wants the snapshot: the engine
# opens every pack itself, and that is not something a cache can help with.
MAP_STORE_READ="${MAP_STORE_READ:-auto}"

POOL_NOW=""
if [ "${MAP_STORE_READ}" = "snapshot" ] && [ -d "${MAPS_FALLBACK}" ] \
   && pool_answers "${MAPS_FALLBACK}"; then
    POOL_NOW="${MAPS_FALLBACK}"
elif [ -d "${MAPS_EXTRA}" ] && pool_answers "${MAPS_EXTRA}"; then
    POOL_NOW="${MAPS_EXTRA}"
elif [ -d "${MAPS_FALLBACK}" ] && pool_answers "${MAPS_FALLBACK}"; then
    echo ">> WARNING: map store ${MAPS_EXTRA} is unreachable; using the local snapshot" \
         "${MAPS_FALLBACK} (maps added since the last snapshot are missing)" >&2
    POOL_NOW="${MAPS_FALLBACK}"
elif [ -d "${MAPS_EXTRA}" ]; then
    echo ">> WARNING: map store ${MAPS_EXTRA} is unreachable and there is no snapshot;" \
         "only the maps inside the image are available" >&2
fi

STORE_NOW=""
if [ -n "${POOL_NOW}" ]; then
    # ONE symlink, not one per pack: fs_cdpath takes a base directory, and the
    # engine re-reads that directory on every rescan. Pointing it at the pool
    # means a pack dropped in later is found without re-linking anything.
    if mkdir -p "${MAP_STORE}" 2>/dev/null \
       && ln -sfn "${POOL_NOW}" "${MAP_STORE}/${FS_GAME}" 2>/dev/null; then
        STORE_NOW="${MAP_STORE}"
        echo ">> shared map pool: ${POOL_NOW} mounted as fs_cdpath ${MAP_STORE}/${FS_GAME}" \
             "($(ls "${POOL_NOW}"/*.pk3 2>/dev/null | wc -l) pk3s, rescan every ${MAPSCAN_SECONDS}s)"
    else
        # Could not build the base path (read-only /warfork?): fall back to the
        # historic per-pack mirror so the pool is at least loadable at boot.
        n=0
        for pk in "${POOL_NOW}"/*.pk3; do
            [ -e "${pk}" ] || continue
            ln -sf "${pk}" "${MOD_DIR}/$(basename "${pk}")" 2>/dev/null && n=$((n+1)) || true
        done
        echo ">> shared map pool: linked ${n} pk3s from ${POOL_NOW} (no fs_cdpath)" >&2
    fi
fi

# --- Discover installed maps + build the rotation ----------------------------
# A map is playable if maps/<name>.bsp exists in a pk3 in a scanned dir. The
# scan and its pack cache live in ../server/mapscan-lib.sh, shared verbatim
# with the Warsow entrypoint (and copied into this image the same way
# crashguard.sh is). Reading the central directory of all ~4,600 packs on every
# boot is tens of seconds on local disk and over twenty minutes against the NFS
# map store; the cache makes a restart with an unchanged pool one directory
# listing. It lives on the persisted wf_racelog mount.
# Beside the entrypoint in the image; ../server/ in a repo checkout, which is
# where the test harness and anyone running this script by hand will find it.
MAPSCAN_LIB="${MAPSCAN_LIB:-$(dirname "$0")/mapscan-lib.sh}"
[ -r "${MAPSCAN_LIB}" ] || MAPSCAN_LIB="$(dirname "$0")/../server/mapscan-lib.sh"
if [ -r "${MAPSCAN_LIB}" ]; then
    # shellcheck disable=SC1090
    . "${MAPSCAN_LIB}"
else
    # An entrypoint that cannot find its own library is a broken image, not a
    # degraded one: booting on with an empty map list would leave the rotation
    # empty and every vote failing, which is far worse than not starting.
    echo ">> FATAL: ${MAPSCAN_LIB} is missing; cannot enumerate installed maps" >&2
    exit 1
fi
INSTALLED_CACHE="${INSTALLED_CACHE:-${MOD_DIR}/racelog/.installed-maps.cache}"

# Read the local snapshot first when the pool is the remote store: the cache is
# keyed on pack size+name, not path, so a pack read from local disk answers for
# the identical pack in the store and a cold cache costs seconds instead of a
# twenty-minute NFS scan with the server unreachable throughout.
[ -n "${POOL_NOW}" ] && warm_installed_cache "${MAPS_FALLBACK}" "${POOL_NOW}"

INSTALLED="$(installed_maps "${WF_DIR}/basewf" "${MOD_DIR}" \
                    ${STORE_NOW:+"${STORE_NOW}/${FS_GAME}"})"
if [ -z "${INSTALLED}" ]; then
    echo ">> WARNING: no maps found in ${WF_DIR}/basewf, ${MOD_DIR}${POOL_NOW:+ or ${POOL_NOW}}." >&2
    echo ">>          Is the shared map pool mounted? The server will start on" >&2
    echo ">>          '${MAP}' and the rotation will be empty." >&2
fi
# Drop maps a moderator has blocked (same central list as the Warsow servers).
# Fail-safe: any fetch error blocks nothing, so a blip never empties rotation.
if [ -n "${INGEST_URL}" ]; then
    BLOCKED="$(curl -fsS --max-time 5 "${INGEST_URL%/api/ingest}/api/game/blocked-maps" 2>/dev/null \
        | tr -d '\r' | grep -vE '^\s*(//|$)' | awk '{print tolower($1)}' || true)"
    [ -n "${BLOCKED}" ] && INSTALLED="$(echo "${INSTALLED}" | grep -vxiF "${BLOCKED}" || true)"
fi
# Curated rotation from mappool.txt — the SAME file the Warsow servers use
# (server/configs/mappool.txt, baked into the image), so the map cycle is
# consistent across both games. One map per line; '#'/blank ignored; only keep
# maps actually installed. Fall back to every installed map if none match.
MAPPOOL_FILE="${MOD_DIR}/mappool.txt"
REQUESTED=""
[ -f "${MAPPOOL_FILE}" ] && REQUESTED="$(grep -vE '^\s*(#|$)' "${MAPPOOL_FILE}" | tr -d '\r' | awk '{print $1}')"
MAPLIST=""
if [ -n "${REQUESTED}" ]; then
    for m in ${REQUESTED}; do
        echo "${INSTALLED}" | grep -qx "${m}" && MAPLIST="${MAPLIST}${m} " || echo ">> mappool: skipping '${m}' (not installed)"
    done
fi
[ -z "${MAPLIST}" ] && MAPLIST="$(echo "${INSTALLED}" | tr '\n' ' ')"
MAPLIST="$(echo "${MAPLIST}" | sed 's/  */ /g;s/^ //;s/ $//')"

# Last gate before the list reaches `set g_maplist "..."` and sv_defaultmap: every word
# must pass the map-name allow-list (mapscan-lib.sh mapname_filter, the same predicate
# the scan applies). installed_maps() already vets its output, so this catches what
# bypasses it (a mappool.txt line) and keeps the guarantee local to the cfg writer.
_ml_before=$(echo "${MAPLIST}" | wc -w)
MAPLIST="$(echo "${MAPLIST}" | tr ' ' '\n' | mapname_filter | tr '\n' ' ' | sed 's/ $//')"
_ml_after=$(echo "${MAPLIST}" | wc -w)
if [ "${_ml_before}" != "${_ml_after}" ]; then
    echo ">> WARNING: dropped $((_ml_before - _ml_after)) map name(s) outside the map-name allow-list from the map list"
fi
# Cap at the engine's 1024-char command-buffer boundary (see design/memory:
# a chopped `set g_maplist` line runs its tail as garbage commands).
if [ "${#MAPLIST}" -gt 1000 ]; then
    MAPLIST="$(echo "${MAPLIST}" | awk '{out="";for(i=1;i<=NF;i++){c=(out==""?$i:out" "$i);if(length(c)>1000)break;out=c}print out}')"
    echo ">> NOTE: g_maplist capped to fit the engine command buffer (curate a mappool for a chosen rotation)"
fi
# Prefer a real installed map to spawn on; fall back to the MAP env default.
[ -n "${MAPLIST%% *}" ] && FIRST_MAP="${MAPLIST%% *}" || FIRST_MAP="${MAP}"
# The engine's last-resort map (sv_defaultmap), read by SV_CheckDefaultMap when
# the server is dead with no map. It MUST differ from the boot map: the only
# moment it is consulted is when the boot map failed to come up, so aiming it at
# FIRST_MAP makes the fallback retry the map that just died and the server never
# recovers. Verified on the Warsow image: sv_defaultmap=FIRST_MAP turned a
# recoverable bad boot map into a server that never spawned a level.
# Second pool entry; empty when the pool is too short, in which case we emit
# nothing and the engine keeps its compiled default (wfdm1).
FALLBACK_MAP="${MAPLIST#* }"
FALLBACK_MAP="${FALLBACK_MAP%% *}"
[ "${FALLBACK_MAP}" = "${MAPLIST}" ] && FALLBACK_MAP=""

# --- generated, env-driven config (exec'd LAST so it wins over default.cfg) ----
# configs/server holds the generated env.cfg; topscores/race, racelog and demos
# must exist before launch because the RS_Api* native writes into them with plain
# libc (it does NOT mkdir), and a missing topscores/race/ makes the first live
# top-scores fetch fail — `top` stays empty until a local finish creates it.
mkdir -p "${MOD_DIR}/configs/server" "${MOD_DIR}/topscores/race" "${MOD_DIR}/racelog" "${MOD_DIR}/demos"
ENV_CFG="${MOD_DIR}/configs/server/env.cfg"
{
    echo "// generated by entrypoint.sh from the container environment - do not edit"
    echo "set sv_hostname \"${SV_HOSTNAME}\""
    echo "set sv_maxclients \"${SV_MAXCLIENTS}\""
    echo "set sv_public \"${SV_PUBLIC}\""
    echo "set g_gametype \"${G_GAMETYPE}\""
    echo "set g_maprotation \"${MAP_ROTATION}\""
    # New packs in the pool load without a restart (patch-mapscan.py).
    echo "set sv_mapscan \"${MAPSCAN_SECONDS}\""
    [ -n "${MAPLIST}" ]            && echo "set g_maplist \"${MAPLIST}\""
    # Idle map rotation (hrace/maprotate.as) deliberately does NOT read MAPLIST:
    # an empty server cycles every installed, non-blocked map — the same pool a
    # `callvote randmap *` already offers here — because MAPLIST is capped at the
    # engine's 1024-char command buffer (~90 names) and pinning the cycle to it
    # left the rest of the mirror reachable only by a human vote.
    #
    # This is the riskier half of that change on WARFORK specifically. A chunk of
    # the ~4,250-pk3 mirror is unloadable on this engine: rotating onto one raises
    # "GClip_SetBrushModel: NULL model in 'trigger_multiple'", which reaches
    # Com_Error(ERR_DROP) -> SV_ShutdownGame — game module unloaded, every client
    # dropped, UDP socket CLOSED (NET_CloseSocket, sv_init.c). The process keeps
    # running, SV_Frame early-returns past its only NET_Sleep, and it spins one
    # core answering nothing. That wedged EU Warfork on 2026-08-06 and again on
    # 2026-08-08 (38h), and US Warfork on 2026-08-09 (12h, aryshok_mew).
    #
    # Warsow is immune to this PARTICULAR defect at the ENGINE level, not by
    # config: racemod_2.1 patched that call site to print, unlink and return
    # instead of G_Error (wsw game/g_clip.cpp). Warfork still runs upstream's
    # fatal version. What makes the full pool acceptable here now is the recovery
    # built since: gamehealth.sh bounces a wedged-but-"Up" engine, the crash guard
    # names the map from its SpawnServer breadcrumb and reports it, and the API
    # quarantines it into the same blocklist this rotation filters on — so a bad
    # map costs one bounce on an EMPTY server and then removes itself network-wide.
    # Set rs_idle_pool by hand on the box to confine rotation if that ever stops
    # keeping up.
    #
    # Arm the engine's own map-load recovery on a RACE map. SV_Frame's
    # `!svs.initialized` branch calls SV_CheckDefaultMap() -> `map
    # $sv_defaultmap`, which is exactly the state the teardown above leaves
    # behind. It ships enabled, but sv_defaultmap defaults to the stock DM map
    # wfdm1 and nothing ever set it, so the one free recovery a race server gets
    # dumped everyone onto deathmatch — which is why a mysterious
    # `SpawnServer: wfdm1` shows up in the logs before a wedge.
    # FALLBACK_MAP (computed above) is the SECOND pool entry, never the boot map.
    # NOTE it is a ONE-SHOT -- svc.autostarted latches and SV_ShutdownGame
    # memsets svs, not svc -- so the SECOND failed load in one process still
    # wedges; crashguard.sh + gamehealth.sh cover that.
    [ -n "${FALLBACK_MAP}" ]       && echo "set sv_defaultmap \"${FALLBACK_MAP}\""
    [ -n "${RCON_PASSWORD}" ]      && echo "set rcon_password \"${RCON_PASSWORD}\""
    [ -n "${SV_UPLOADS_BASEURL}" ] && echo "set sv_uploads_baseurl \"${SV_UPLOADS_BASEURL}\""
    echo "set sv_demodir \"\""
    # Per-client demo capture now EXISTS on Warfork: the race-demo subsystem is
    # vendored in as server/sv_racedemos.c and the three Client natives are bound
    # by warfork/enginepatches/patch-racedemo-natives.py, so the script stubs are
    # gone and hrace.as/player.as drive real recordings. (Before that, capture was
    # stubbed while RACE_ReportWrDemo still fired, so every Warfork PB minted a
    # permanent 404 on the site — hence the 19 dead player_demo rows from
    # 2026-07-28..08-01, when this was 1 against a stubbed build.)
    echo "set rs_record_demos \"1\""
    # Warfork's APP_DEMO_EXTENSION_STR is .wfdz22, not Warsow's .wdz20. The engine
    # appends it itself; this tells hrace/demos.as which one to put in the path it
    # REPORTS to the web, so the download link matches the file on disk.
    echo "set rs_demo_ext \"${DEMO_EXT:-.wfdz22}\""
    if [ -n "${INGEST_URL}" ]; then
        base="${INGEST_URL%/api/ingest}"
        echo "set rs_api_url \"${INGEST_URL}\""
        echo "set rs_api_version \"${VERSION_NAME}\""
        [ -n "${INGEST_TOKEN}" ] && echo "set rs_api_token \"${INGEST_TOKEN}\""
        echo "set rs_api_top_url \"${base}/api/game/topscores\""
        echo "set rs_api_ghost_url \"${base}/api/ingest/ghost\""
        echo "set rs_wr_ghost_url \"${base}/api/game/ghost\""
        echo "set rs_api_flag_url \"${base}/api/game/flag\""
        echo "set rs_api_blocked_url \"${base}/api/game/blocked-maps\""
        echo "set rs_api_mapweapons_url \"${base}/api/game/map-weapons\""
        echo "set rs_api_motd_url \"${base}/api/game/motd\""
        echo "set rs_api_announce_url \"${base}/api/game/announcements\""
        echo "set rs_api_ranks_url \"${base}/api/game/ranks\""
        echo "set rs_api_player_record_url \"${base}/api/game/player-record\""
        echo "set rs_api_savedstart_get_url \"${base}/api/game/saved-start\""
        echo "set rs_api_savedstart_post_url \"${base}/api/ingest/saved-start\""
        echo "set rs_api_lastmaps_url \"${base}/api/game/last-maps\""
        echo "set rs_api_awards_url \"${base}/api/game/awards\""
        # Tournaments (hrace/tournament.as): the shared calendar feed the
        # gametype polls, and the server-token-authed POST a player's
        # "/tournament <code>" redeems through. Empty = feature off in-game.
        # A LIVE tournament is announced in-game on join, on start, and every
        # rs_tourney_announce_interval seconds (default 600, archived).
        echo "set rs_api_tourney_url \"${base}/api/game/tournament\""
        echo "set rs_api_tourney_join_url \"${base}/api/game/tournament/join\""
        # Concluded 1v1 duels (hrace/duel.as): one POST when a duel ends, so
        # the match-up and its result show on both players' profiles.
        echo "set rs_api_duel_url \"${base}/api/game/duel\""
        # Finished runs on the meta map (hrace/metamap.as): the seed board, not
        # a leaderboard. See server/entrypoint.sh for why it is its own endpoint.
        echo "set rs_api_random_url \"${base}/api/game/random\""
    fi
    # Cross-server (cross-GAME) player mesh. Empty peers/tag = off. Uses the same
    # RS_Mirror* natives + wire protocol as the Warsow servers, so a Warfork node
    # meshes with them directly (see docs/warfork-port-design.md §11).
    if [ -n "${MIRROR_PEERS}" ] && [ -n "${MIRROR_TAG}" ]; then
        echo "set rs_mirror_tag \"${MIRROR_TAG}\""
        echo "set rs_mirror_port \"${MIRROR_PORT}\""
        echo "set rs_mirror_peers \"${MIRROR_PEERS}\""
        [ -n "${MIRROR_SECRET}" ] && echo "set rs_mirror_secret \"${MIRROR_SECRET}\""
    elif [ -n "${MIRROR_PEERS}" ]; then
        echo ">> WARNING: MIRROR_PEERS set but MIRROR_TAG empty; mesh stays OFF." >&2
    fi
    # In-game server hopping (/servers, /hop) - hrace/serverhop.as.
    if [ -n "${HOP_SERVERS}" ] && [ -n "${HOP_GAME}" ]; then
        echo "set rs_hop_servers \"${HOP_SERVERS}\""
        echo "set rs_hop_game \"${HOP_GAME}\""
    fi
} > "${ENV_CFG}"

echo ">> ${SV_HOSTNAME}: gametype=${G_GAMETYPE} port=${SV_PORT} mirror=${MIRROR_TAG:-off} version=\"${VERSION_NAME}\""

# --- launch (sv_port6 must be set independently; env.cfg exec'd last) ----------
set -- \
    +set fs_basepath "${WF_DIR}" \
    +set fs_usehomedir 0 \
    +set fs_game "${FS_GAME}" \
    +set dedicated 1 \
    +set sv_port "${SV_PORT}" \
    +set sv_port6 "${SV_PORT}" \
    +set sv_http 1 \
    +set sv_http_port "${SV_HTTP_PORT}" \
    +exec configs/server/server.cfg \
    +exec configs/server/env.cfg
# NOTE: `+map` is deliberately NOT baked into "$@". It is appended per launch
# inside the supervise loop so the boot map can change between relaunches — a
# fixed +map above the loop is what turns one bad boot map into an unbreakable
# 5-second bootloop. EXTRA_ARGS still lands after it, so WF_EXTRA_ARGS keeps
# working as the operator override.
[ -n "${EXTRA_ARGS}" ] && set -- "$@" ${EXTRA_ARGS}

# --- console tap --------------------------------------------------------------
# The crash guard attributes a failed load to a map by reading the engine's own
# `SpawnServer: <map>` line, so the console has to pass through this shell. This
# tier has never had a console FIFO (docker-compose.warfork.yml sets LOG_SHIP,
# but nothing here consumes it — log SHIPPING is still not implemented on
# Warfork), so this is the minimal version: echo every line straight back out so
# `docker logs` is unchanged, and hand it to the tap.
#
# Three safety properties, ported deliberately from server/entrypoint.sh rather
# than reinvented:
#  1. fd 9 is held O_RDWR for the whole container lifetime. On Linux that never
#     blocks, so a reader is ALWAYS present: the engine's `> FIFO` open cannot
#     block and its writes cannot EPIPE, even between engine restarts.
#  2. The drainer is respawned if it ever dies, so draining always resumes —
#     a full pipe would back-pressure and stall the engine.
#  3. The read loop uses builtins only. It never forks, so it never reaps, and
#     a fork per line would leak a zombie per line.
CONSOLE_FIFO=""
DRAINER_PID=""
console_drainer() {
    while IFS= read -r _line; do
        printf '%s\n' "${_line}"
        cg_scan_line "${_line}"
    done
}
if [ "${CG_ENABLED}" = "1" ]; then
    CONSOLE_FIFO="$(mktemp -u "${TMPDIR:-/tmp}/wf-console.XXXXXX")"
    if mkfifo "${CONSOLE_FIFO}" 2>/dev/null; then
        exec 9<> "${CONSOLE_FIFO}"
        ( while true; do console_drainer <&9; sleep 1; done ) &
        DRAINER_PID=$!
        echo ">> console tap active for the crash guard"
    else
        echo ">> WARNING: could not create the console FIFO; map attribution is OFF" >&2
        CONSOLE_FIFO=""
    fi
fi

# --- supervise loop -----------------------------------------------------------
# The engine deliberately runs as a background CHILD rather than via `exec`.
# Two things depend on it not being PID 1:
#
#  1. gamehealth.sh (the Docker healthcheck) restarts a wedged engine by
#     signalling it. The kernel discards in-namespace signals to PID 1 unless
#     PID 1 installed a handler, so `kill -9 1` from inside the container
#     reports success and does nothing — verified against this very image.
#  2. A crash then costs ~5s here instead of a full container recreate, matching
#     the Warsow tier (server/entrypoint.sh) so both games behave the same and
#     the admin panel's restart copy is true of either.
#
# The TERM trap forwards the signal so `docker stop` still shuts the engine down
# cleanly (final topscores write, rs_api queue drain) instead of letting it be
# SIGKILLed when the stop grace expires.
ENGINE_PIDFILE="${ENGINE_PIDFILE:-/tmp/engine.pid}"
server_pid=""
shutdown() {
    echo "Shutting down."
    rm -f "${ENGINE_PIDFILE}" 2>/dev/null || true
    if [ -n "${server_pid}" ]; then
        kill -TERM "${server_pid}" 2>/dev/null || true
        wait "${server_pid}" 2>/dev/null || true
    fi
    [ -n "${DRAINER_PID}" ] && kill "${DRAINER_PID}" 2>/dev/null || true
    exit 0
}
trap shutdown INT TERM

cg_init

while true; do
    # Recomputed EVERY iteration: skips maps this box has already watched the
    # engine die on, and re-fetches the central blocklist so a map another node
    # quarantined never becomes this node's boot map.
    boot_map="$(cg_pick_map "${FIRST_MAP}")"
    cg_arm "${boot_map}"
    launched_at="$(date +%s)"
    echo ">> launching wf_server.x86_64 $*${STORE_NOW:+ +set fs_cdpath ${STORE_NOW}} +map ${boot_map}"
    # Line-buffer so `docker logs` isn't frozen mid-startup by glibc pipe buffering.
    # With the tap up, stdout+stderr go through the FIFO (a plain `>` redirect, so
    # $! is still the ENGINE — the TERM trap and `wait` must target it directly).
    if [ -n "${CONSOLE_FIFO}" ]; then
        stdbuf -oL -eL "${WF_DIR}/wf_server.x86_64" "$@" ${STORE_NOW:+ +set fs_cdpath "${STORE_NOW}"} +map "${boot_map}" > "${CONSOLE_FIFO}" 2>&1 &
    else
        stdbuf -oL -eL "${WF_DIR}/wf_server.x86_64" "$@" ${STORE_NOW:+ +set fs_cdpath "${STORE_NOW}"} +map "${boot_map}" &
    fi
    server_pid=$!
    echo "${server_pid}" > "${ENGINE_PIDFILE}" 2>/dev/null || true
    # Capture the status rather than discarding it; `|| status=$?` is required
    # under `set -e`, where a bare failing `wait` would abort the script.
    status=0
    wait "${server_pid}" || status=$?
    server_pid=""
    rm -f "${ENGINE_PIDFILE}" 2>/dev/null || true
    ran=$(( $(date +%s) - launched_at ))
    echo ">> server exited (status ${status}) after ${ran}s"
    cg_verdict "${status}" "${ran}"
    cg_sleep
done
