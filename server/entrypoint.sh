#!/bin/sh
# ---------------------------------------------------------------------------
# Warsow 2.1.2 dedicated race server launcher.
#
# All tunables are provided through environment variables (see docker-compose
# .yml / the README). The server is kept alive with a restart loop, mirroring
# the community start.sh so a crash or map-change fault comes straight back up.
# ---------------------------------------------------------------------------
set -eu

WARSOW_DIR="${WARSOW_DIR:-/warsow}"
FS_GAME="${FS_GAME:-racemod}"

# --- Configurable server identity / networking ------------------------------
SV_HOSTNAME="${SV_HOSTNAME:-Dockerized Warsow Race}"
SV_MAXCLIENTS="${SV_MAXCLIENTS:-16}"
SV_PUBLIC="${SV_PUBLIC:-0}"                 # 1 = advertise to master servers
SV_PORT="${SV_PORT:-44400}"
RCON_PASSWORD="${RCON_PASSWORD:-}"
G_GAMETYPE="${G_GAMETYPE:-hrace}"
MAP_ROTATION="${MAP_ROTATION:-2}"           # 0 none, 1 sequential, 2 random
SV_UPLOADS_BASEURL="${SV_UPLOADS_BASEURL:-}"  # client-reachable HTTP pak mirror (optional)
INGEST_URL="${INGEST_URL:-}"                # central stats /api/ingest; empty = no direct reporting
INGEST_TOKEN="${INGEST_TOKEN:-}"            # per-server bearer token for the ingest endpoint
VERSION_NAME="${VERSION_NAME:-wsw 2.1}"     # game version records file under on the stats site
# Console log shipping: tee the engine's stdout to the stats site's admin log
# view (POST /api/ingest/log). Needs INGEST_URL + INGEST_TOKEN; LOG_SHIP=0 off.
LOG_SHIP="${LOG_SHIP:-1}"                    # 1 = ship console logs, 0 = disable
# Shared map store (docs/shared-maps.md). The store is mounted at
# ${MAP_STORE}/<fs_game>/ and handed to the engine as fs_cdpath, an extra base
# path it scans for packs, so nothing is copied or symlinked. On the box that
# owns the store it is local disk. On the others it is an NFS mount, with a
# periodically refreshed local snapshot at ${MAP_STORE_FALLBACK} used whenever
# the store cannot be reached.
MAP_STORE="${MAP_STORE:-${WARSOW_DIR:-/warsow}/shared}"
MAP_STORE_FALLBACK="${MAP_STORE_FALLBACK:-${WARSOW_DIR:-/warsow}/shared-fallback}"
MAP_STORE_TIMEOUT="${MAP_STORE_TIMEOUT:-5}"  # seconds to wait on a sick mount
# Rescan for new map packs this often while a map runs (patched engine,
# enginepatches/patch-mapscan.py); 0 = only at restart.
MAPSCAN_SECONDS="${MAPSCAN_SECONDS:-60}"
LOG_FLUSH_SECS="${LOG_FLUSH_SECS:-5}"       # max seconds a line waits before it is POSTed
LOG_BATCH_LINES="${LOG_BATCH_LINES:-100}"   # or POST early once this many lines have queued
# Cross-server player mirroring (UDP mesh between peered race servers).
MIRROR_PEERS="${MIRROR_PEERS:-}"            # "hostB:44450 hostC:44450"; empty = mirroring off
MIRROR_SECRET="${MIRROR_SECRET:-}"          # shared HMAC key (hex recommended: openssl rand -hex 24);
                                            # empty = source-IP allowlist mode, LAN/testing only.
                                            # Must not contain '"' or ';' (it is emitted into a cfg line).
MIRROR_PORT="${MIRROR_PORT:-44450}"         # local mirror UDP bind port
MIRROR_TAG="${MIRROR_TAG:-}"                # short server id shown as [TAG] in mirrored chat
# In-game server hopping (hrace/serverhop.as): the shared list of every Racesow
# server (tag;Display Name;game;host:port, entries joined by '|'), and this box's
# game which filters the list to same-game peers + drops this box's own entry.
# HOP_GAME defaults from the -ws / -wf MIRROR_TAG suffix, so no per-box config is
# needed; each field is protected by the surrounding quotes when written to cfg.
HOP_SERVERS="${HOP_SERVERS:-eu-ws;Racesow EU Warsow;warsow;eu.frankfurt.racesow.org:44400|us-ws;Racesow US Warsow;warsow;us.east.racesow.org:44400|eu-wf;Racesow EU Warfork;warfork;eu.frankfurt.racesow.org:44410|us-wf;Racesow US Warfork;warfork;us.east.racesow.org:44410}"
HOP_GAME="${HOP_GAME:-}"
if [ -z "${HOP_GAME}" ]; then
    case "${MIRROR_TAG}" in
        *-wf) HOP_GAME="warfork" ;;
        *-ws) HOP_GAME="warsow" ;;
    esac
fi

# Scalar cvars written into env.cfg. A numeric one must BE a number (not "16\"; quit"),
# an identifier-like one must stay inside its charset. Refuse to start rather than
# emit a line that breaks out of its quotes (map names are vetted separately, below).
for _cv in SV_MAXCLIENTS SV_PUBLIC MAP_ROTATION MAPSCAN_SECONDS; do
    eval "_val=\${${_cv}:-}"
    case "${_val}" in
        '' | *[!0-9]*)
            echo ">> ERROR: ${_cv} must be a non-negative integer (got '${_val}'). Refusing to start."
            exit 1
            ;;
    esac
done
for _cv in G_GAMETYPE HOP_GAME; do
    eval "_val=\${${_cv}:-}"
    case "${_val}" in
        *[!A-Za-z0-9_.-]*)
            echo ">> ERROR: ${_cv} may only contain letters, digits, '_', '.' and '-' (got '${_val}'). Refusing to start."
            exit 1
            ;;
    esac
done
[ -n "${G_GAMETYPE}" ] || { echo ">> ERROR: G_GAMETYPE is empty. Refusing to start."; exit 1; }

EXTRA_ARGS="${EXTRA_ARGS:-}"

cd "${WARSOW_DIR}"

# --- Ensure the stats output dirs are writable by the server user -----------
# The racemod writes records to topscores/ and (our fork) per-finish events to
# racelog/events.log under the mod dir. These are bind-mounted from the host;
# if the host pre-created events.log as another user the append silently fails
# (the mod now logs it, but pre-creating here as our uid avoids it entirely).
MOD_DIR="${WARSOW_DIR}/${FS_GAME}"

# Bad-map crash recovery: the console tap, the per-launch boot-map choice, the
# local quarantine and the relaunch backoff. Sourced here (before the console
# drainer and the restart loop, both of which call into it) so CG_ENABLED is
# defined by the time anything branches on it. Falls back to inert stubs if the
# file is missing, so an older image layout still boots.
CRASHGUARD_SH="${CRASHGUARD_SH:-$(dirname "$0")/crashguard.sh}"
if [ -r "${CRASHGUARD_SH}" ]; then
    # shellcheck disable=SC1090  # path is image-layout dependent, resolved above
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

# Clear any stale extracted game modules. The engine unpacks libgame_x86_64.so
# from modules_racesow_21pure.pk3 into a tempmodules_* dir and reuses it if
# present; wiping it guarantees the current (patched) module is re-extracted
# after an image rebuild or module change.
rm -rf "${MOD_DIR}"/tempmodules_* 2>/dev/null || true

for d in "${MOD_DIR}/racelog" "${MOD_DIR}/topscores/race"; do
    mkdir -p "${d}" 2>/dev/null || true
done
if [ -w "${MOD_DIR}/racelog" ]; then
    touch "${MOD_DIR}/racelog/events.log" 2>/dev/null || true
fi
if [ -e "${MOD_DIR}/racelog/events.log" ] && [ ! -w "${MOD_DIR}/racelog/events.log" ]; then
    echo ">> WARNING: ${MOD_DIR}/racelog/events.log is not writable by $(id -un) (uid $(id -u));" \
         "race finishes will NOT be recorded. Fix host ownership (chown $(id -u) on ./server/racelog)."
fi

# --- Expose mounted map packs to the engine ---------------------------------
# Warsow only scans pk3 files that live directly inside a game directory
# (basewsw / the mod dir). Symlink any pk3s from the read-only /warsow/maps_extra
# mount into the mod dir so extra map packs load without rebuilding the image.
MAPS_EXTRA="${WARSOW_DIR}/maps_extra"
if [ -d "${MAPS_EXTRA}" ]; then
    for pk in "${MAPS_EXTRA}"/*.pk3; do
        [ -e "${pk}" ] || continue
        ln -sf "${pk}" "${WARSOW_DIR}/${FS_GAME}/$(basename "${pk}")" 2>/dev/null || true
    done
fi

# --- Pick the map store for this launch ----------------------------------------
# Prints the directory to pass as fs_cdpath: the live store if it answers,
# else the local snapshot, else nothing. "Answers" means that within
# MAP_STORE_TIMEOUT it shows the store's sentinel file or at least one pack.
# A dead `soft` NFS mount fails that check instead of hanging. An NFS mount
# that never came up leaves an empty mountpoint, which fails it too. So a
# broken link sends the engine to the snapshot rather than to an empty map list.
store_answers() {
    timeout "${MAP_STORE_TIMEOUT}" sh -c '
        d="$1/$2"
        [ -e "$d/.racesow-map-store" ] && exit 0
        for pk in "$d"/*.pk3; do [ -e "$pk" ] && exit 0; done
        exit 1' _ "$1" "${FS_GAME}" 2>/dev/null
}
# Which copy the ENGINE reads. "auto" (the default) prefers the store and
# falls back to the snapshot; "snapshot" reads the local copy even when the
# store answers.
#
# Set it to snapshot on a box whose store is a mount across a slow link. The
# pack cache made the entrypoint's own scan affordable there, but the engine
# then opens all ~4,600 packs itself to build its pak list, and over the
# EU->US mount that alone left the server unhealthy past ten minutes -- longer
# than the healthcheck's start_period, so the watchdog would restart it into a
# loop. Local disk boots in 72 s. The snapshot is at most one sync behind
# (racesow-map-snapshot.timer, every five minutes), and the engine's own
# sv_mapscan then picks a new pack up within the minute.
#
# The sync still pulls FROM the store: MAP_STORE_DIR stays the mount, which is
# also what map-snapshot.sh reads, so the two do not have to agree.
MAP_STORE_READ="${MAP_STORE_READ:-auto}"

pick_map_store() {
    if [ "${MAP_STORE_READ}" = "snapshot" ] && [ -d "${MAP_STORE_FALLBACK}/${FS_GAME}" ] \
       && store_answers "${MAP_STORE_FALLBACK}"; then
        echo "${MAP_STORE_FALLBACK}"
    elif [ -d "${MAP_STORE}/${FS_GAME}" ] && store_answers "${MAP_STORE}"; then
        echo "${MAP_STORE}"
    elif [ -d "${MAP_STORE_FALLBACK}/${FS_GAME}" ] && store_answers "${MAP_STORE_FALLBACK}"; then
        echo ">> WARNING: map store ${MAP_STORE} is unreachable; using the local snapshot" \
             "${MAP_STORE_FALLBACK} (maps added since the last snapshot are missing)" >&2
        echo "${MAP_STORE_FALLBACK}"
    else
        [ -d "${MAP_STORE}/${FS_GAME}" ] && \
            echo ">> WARNING: map store ${MAP_STORE} is unreachable and there is no snapshot;" \
                 "only the maps inside the image are available" >&2
        echo ""
    fi
}
STORE_NOW="$(pick_map_store)"
[ -n "${STORE_NOW}" ] && echo ">> map store: ${STORE_NOW}/${FS_GAME}"

# --- Export downloadable paks for the optional HTTP pak server ---------------
# When the pakshare volume is mounted (see docker-compose.yml pakserver), copy
# the mod dir's pk3s there (dereferencing map-pack symlinks) so nginx can serve
# them at <SV_UPLOADS_BASEURL>/racemod/<pak>. Called before every server
# (re)launch so pak changes and first-run volume-ownership races self-heal.
export_pakshare() {
    [ -d /pakshare ] || return 0
    mkdir -p /pakshare/racemod 2>/dev/null || true
    # -u: with a full map mirror this is ~12 GB of pk3s; only copy what
    # changed so restarts don't redo the whole export every time.
    for pk in "${MOD_DIR}"/*.pk3; do
        [ -e "${pk}" ] && cp -uLf "${pk}" /pakshare/racemod/ 2>/dev/null || true
    done
    # Replay demos: the engine writes per-run WR demos under demos/server/<map>/;
    # mirror them (dropping the "server/" layer) into /pakshare/demos so nginx
    # serves them at <base>/demos/<map>/<file>.wdz20 — the two-segment path the
    # web stores/validates and hrace/demos.as reconstructs.
    if [ -d "${MOD_DIR}/demos/server" ]; then
        mkdir -p /pakshare/demos 2>/dev/null || true
        cp -uLrf "${MOD_DIR}/demos/server/." /pakshare/demos/ 2>/dev/null || true
    fi
}
export_pakshare

# --- Discover every installed map -------------------------------------------
# A map is playable if a maps/<name>.bsp exists inside a pk3 in a directory the
# engine actually scans: basewsw and the mod dir, in the install and in the
# map store (fs_cdpath). The scan and its pack cache live in mapscan-lib.sh,
# shared with the Warfork entrypoint; the cache sits on the persisted racelog
# mount so a container recreate does not throw it away.
MAPSCAN_LIB="${MAPSCAN_LIB:-$(dirname "$0")/mapscan-lib.sh}"
if [ -r "${MAPSCAN_LIB}" ]; then
    # shellcheck disable=SC1090
    . "${MAPSCAN_LIB}"
else
    # Never boot with a silently empty map list: an entrypoint that cannot find
    # its own library is a broken image, not a degraded one.
    echo ">> FATAL: ${MAPSCAN_LIB} is missing; cannot enumerate installed maps" >&2
    exit 1
fi
INSTALLED_CACHE="${INSTALLED_CACHE:-${MOD_DIR}/racelog/.installed-maps.cache}"

# Read the local snapshot first when the store is remote: the cache is keyed on
# pack size+name, so a pack read from local disk answers for the same pack in
# the store, and a cold cache costs seconds instead of a twenty-minute NFS scan.
[ -n "${STORE_NOW}" ] && warm_installed_cache "${MAP_STORE_FALLBACK}/${FS_GAME}" "${STORE_NOW}/${FS_GAME}"

INSTALLED="$(installed_maps "${WARSOW_DIR}/basewsw" "${WARSOW_DIR}/${FS_GAME}" \
                    ${STORE_NOW:+"${STORE_NOW}/basewsw" "${STORE_NOW}/${FS_GAME}"})"

# --- Drop maps a moderator has blocked (central API) -------------------------
# GET /api/game/blocked-maps returns one lowercased map name per line. Removing
# them from INSTALLED here excludes them from BOTH the curated mappool and the
# fallback below — i.e. from the vote pool and the map cycle. Fail-safe: any
# fetch error (API down, no INGEST_URL) blocks nothing, so a network blip can
# never empty the rotation.
if [ -n "${INGEST_URL}" ]; then
    BLOCKED="$(curl -fsS --max-time 5 "${INGEST_URL%/api/ingest}/api/game/blocked-maps" 2>/dev/null \
        | tr -d '\r' | grep -vE '^\s*(//|$)' | awk '{print tolower($1)}' || true)"
    if [ -n "${BLOCKED}" ]; then
        before=$(echo "${INSTALLED}" | grep -c . || true)
        INSTALLED="$(echo "${INSTALLED}" | grep -vxiF "${BLOCKED}" || true)"
        after=$(echo "${INSTALLED}" | grep -c . || true)
        echo ">> blocked maps excluded from rotation: $((before - after)) (blocklist had $(echo "${BLOCKED}" | grep -c .))"
    fi
fi

# --- Build the map list from mappool.txt ------------------------------------
# One map name per line; blank lines and '#' comments ignored. Only keep maps
# that are actually installed so the server never rotates onto a missing map.
MAPPOOL_FILE="${WARSOW_DIR}/${FS_GAME}/mappool.txt"
REQUESTED=""
if [ -f "${MAPPOOL_FILE}" ]; then
    REQUESTED="$(grep -vE '^\s*(#|$)' "${MAPPOOL_FILE}" | tr -d '\r' | awk '{print $1}')"
fi

MAPLIST=""
if [ -n "${REQUESTED}" ]; then
    for m in ${REQUESTED}; do
        if echo "${INSTALLED}" | grep -qx "${m}"; then
            MAPLIST="${MAPLIST}${m} "
        else
            echo ">> skipping '${m}' from mappool: not installed"
        fi
    done
fi
# Fall back to every installed map if the pool is empty / none matched.
if [ -z "${MAPLIST}" ]; then
    MAPLIST="$(echo "${INSTALLED}" | tr '\n' ' ')"
fi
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

# The engine executes env.cfg through a 1024-char per-command buffer
# (MAX_STRING_CHARS): a longer `set g_maplist "..."` line gets chopped there,
# corrupting the list and executing the tail as garbage commands. With a big
# map mirror (scripts/fetch-maps.sh) the full installed list runs to tens of
# KB, so cap it at a map-name boundary. Rotation then covers only the maps
# that fit — curate mappool.txt to choose which maps rotate.
MAPLIST_MAX=1000
if [ "${#MAPLIST}" -gt "${MAPLIST_MAX}" ]; then
    installed_count=$(echo "${MAPLIST}" | wc -w)
    MAPLIST="$(echo "${MAPLIST}" | awk -v max="${MAPLIST_MAX}" '{
        out = ""
        for (i = 1; i <= NF; i++) {
            cand = (out == "" ? $i : out " " $i)
            if (length(cand) > max) break
            out = cand
        }
        print out
    }')"
    kept_count=$(echo "${MAPLIST}" | wc -w)
    echo ">> WARNING: ${installed_count} maps installed, but g_maplist only holds ${kept_count}"
    echo ">>          (the engine caps command lines at 1024 chars). Rotation uses the"
    echo ">>          first ${kept_count} alphabetically; set mappool.txt to pick the rotation."
fi

FIRST_MAP="${MAPLIST%% *}"
: "${FIRST_MAP:=race}"

# The engine's own last-resort map (sv_defaultmap, consulted by
# SV_CheckDefaultMap when the server finds itself dead with no map). It must be
# a DIFFERENT map from the boot map: the only time the engine reads it is when
# the boot map did not come up, so pointing it at FIRST_MAP guarantees the
# fallback retries the map that just failed and the server stays dead. That is
# not hypothetical — booting with sv_defaultmap=FIRST_MAP turned a recoverable
# "Couldn't find map: ui" into a server that never spawned a level at all,
# while the stock default recovered it.
#
# So: the SECOND entry of the vetted pool. Empty when the pool has fewer than
# two entries, in which case we emit nothing and the engine keeps its own
# compiled default (wdm1/wfdm1) — a stock deathmatch map is a poor race
# fallback, but a working one beats a broken one.
FALLBACK_MAP="${MAPLIST#* }"
FALLBACK_MAP="${FALLBACK_MAP%% *}"
[ "${FALLBACK_MAP}" = "${MAPLIST}" ] && FALLBACK_MAP=""

# --- Mirror mesh sanity checks ------------------------------------------------
# The peers list rides in a single generated cfg line, so it shares the
# engine's 1024-char command buffer hazard with g_maplist above: a chopped
# line corrupts the list and executes the tail as garbage commands. Truncate
# at a host:port boundary long before that.
if [ -n "${MIRROR_PEERS}" ] && [ -z "${MIRROR_TAG}" ]; then
    echo ">> WARNING: MIRROR_PEERS is set but MIRROR_TAG is empty; player mirroring stays OFF."
    MIRROR_PEERS=""
fi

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

# Each MIRROR_* value is emitted as `set rs_mirror_X "..."` and exec'd by the
# engine. A '"', ';' or newline in a value closes the quoted token early, so
# the tail runs as its own console command (e.g. a stray `quit` bootloops the
# server). Reject those characters outright rather than silently corrupting
# config — a secret in particular must survive verbatim or auth fails on every
# packet with no obvious cause.
if [ -n "${MIRROR_PEERS}" ]; then
    for _mv in TAG PORT PEERS SECRET; do
        eval "_val=\${MIRROR_${_mv}}"
        case "${_val}" in
            *'"'* | *';'* | *'
'*)
                echo ">> ERROR: MIRROR_${_mv} contains a quote, semicolon or newline, which would"
                echo ">>        break the generated env.cfg line. Refusing to start. Use a value"
                echo ">>        without those characters (secrets: openssl rand -hex 24)."
                exit 1
                ;;
        esac
    done
    # A secret/tag longer than the engine's ~1000-char cfg-line budget would be
    # silently chopped — a truncated secret then mismatches every peer with no
    # error. Fail fast (no safe truncate-at-boundary exists for a key).
    if [ "${#MIRROR_SECRET}" -gt 900 ]; then
        echo ">> ERROR: MIRROR_SECRET exceeds the engine's 1024-char cfg-line buffer."
        echo ">>        Use a short key, e.g. openssl rand -hex 24."
        exit 1
    fi
    if [ "${#MIRROR_TAG}" -gt 16 ]; then
        echo ">> ERROR: MIRROR_TAG '${MIRROR_TAG}' is too long (max 16 chars)."
        exit 1
    fi
    # Source-IP allowlist mode (no shared secret, no sign key) trusts any packet
    # from a peer's IP; UDP sources are spoofable. The engine refuses it unless
    # RS_MIRROR_INSECURE_LAN=1 (MIRROR_INSECURE_LAN), so say which one this is.
    if [ -z "${MIRROR_SECRET}" ] && [ "${_have_sign_key}" != 1 ]; then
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
fi

MIRROR_PEERS_MAX=950
if [ "${#MIRROR_PEERS}" -gt "${MIRROR_PEERS_MAX}" ]; then
    full_count=$(echo "${MIRROR_PEERS}" | wc -w)
    MIRROR_PEERS="$(echo "${MIRROR_PEERS}" | awk -v max="${MIRROR_PEERS_MAX}" '{
        out = ""
        for (i = 1; i <= NF; i++) {
            cand = (out == "" ? $i : out " " $i)
            if (length(cand) > max) break
            out = cand
        }
        print out
    }')"
    kept_count=$(echo "${MIRROR_PEERS}" | wc -w)
    echo ">> WARNING: MIRROR_PEERS lists ${full_count} peers but only ${kept_count} fit the"
    echo ">>          engine's 1024-char cfg-line buffer; the rest are dropped."
fi

echo "=============================================================="
echo " Warsow 2.1.2 dedicated race server"
echo "   hostname   : ${SV_HOSTNAME}"
echo "   gametype   : ${G_GAMETYPE}   (fs_game=${FS_GAME})"
echo "   maxclients : ${SV_MAXCLIENTS}   public=${SV_PUBLIC}   port=${SV_PORT}"
echo "   first map  : ${FIRST_MAP}"
echo "   map pool   : ${MAPLIST:-<none found>}"
if [ -n "${MIRROR_PEERS}" ]; then
    echo "   mirror     : tag=${MIRROR_TAG} port=${MIRROR_PORT} peers=${MIRROR_PEERS}"
fi
echo "=============================================================="

# --- Environment-derived cvars ------------------------------------------------
# The engine caps the command line at MAX_NUM_ARGVS words, so everything that
# can wait until config-exec time goes into a generated env.cfg (executed
# after server.cfg so it wins overlaps). Only cvars needed before configs run
# stay on the command line: fs_* (filesystem bootstrap), dedicated, sv_port
# (socket opens during init) and sv_http (latched; the built-in HTTP server
# would start during init — it stays off: pk3 downloads use the patched UDP
# transfer over the game port instead, which needs no extra ports and avoids
# Docker-NAT issues; see the pakserver service for the HTTP alternative).
ENV_CFG="${MOD_DIR}/configs/server/env.cfg"
{
    echo "// generated by entrypoint.sh from the container environment — do not edit"
    echo "set sv_hostname \"${SV_HOSTNAME}\""
    echo "set sv_maxclients \"${SV_MAXCLIENTS}\""
    echo "set sv_public \"${SV_PUBLIC}\""
    echo "set g_gametype \"${G_GAMETYPE}\""
    echo "set g_maprotation \"${MAP_ROTATION}\""
    echo "set g_maplist \"${MAPLIST}\""
    # Idle map rotation (hrace/maprotate.as) is deliberately NOT confined to
    # MAPLIST: an empty server cycles every installed, non-blocked map, the same
    # pool `callvote randmap *` offers. MAPLIST is capped at the engine's
    # 1024-char command buffer (~90 names), so pinning the cycle to it meant an
    # unattended box rotated a sliver of the mirror forever. The module's
    # rs_idle_pool cvar still confines rotation when set; nothing sets it here,
    # and it is the lever to reach for if bad maps ever need excluding faster
    # than the central blocklist/quarantine can retire them.
    # Engine-level map-load recovery, aimed at a race map. When a map fails to
    # load the engine raises Com_Error(ERR_DROP), which tears the server down
    # (game module unloaded, UDP socket closed, svs.initialized=false) and
    # longjmps out. From then on SV_Frame takes its `!svs.initialized` branch,
    # which calls SV_CheckDefaultMap() -> `map $sv_defaultmap`. That recovery
    # already ships and already works; it just pointed at the stock DEATHMATCH
    # map, because nothing ever set the cvar. FALLBACK_MAP (computed above) is
    # the second entry of the vetted pool — deliberately NOT the boot map, see
    # the comment there. Omitted entirely when the pool is too short, so the
    # engine keeps its own working default rather than getting a broken one.
    #
    # Two limits, deliberately not papered over here:
    #  - It is a ONE-SHOT. svc.autostarted (sv_main.c) latches on first use and
    #    SV_ShutdownGame memsets svs, not svc, so a second failed load in the
    #    same process wedges at 100% CPU. crashguard.sh + gamehealth.sh cover that.
    #  - It recovers the PROCESS, not the SESSION: the ERR_DROP teardown already
    #    sent SV_FinalMessage and freed svs.clients, so every player is dropped
    #    to the connfailed menu and must reconnect by hand.
    [ -n "${FALLBACK_MAP}" ]       && echo "set sv_defaultmap \"${FALLBACK_MAP}\""
    [ -n "${RCON_PASSWORD}" ]      && echo "set rcon_password \"${RCON_PASSWORD}\""
    # HTTP pak mirror: when set, the engine redirects pak downloads there
    # instead of the (patched) UDP transfer. Must be reachable by game clients.
    [ -n "${SV_UPLOADS_BASEURL}" ] && echo "set sv_uploads_baseurl \"${SV_UPLOADS_BASEURL}\""
    # New packs in the map store load without a restart (patch-mapscan.py).
    echo "set sv_mapscan \"${MAPSCAN_SECONDS}\""
    # Pin the demo output dir so the WR-demo path the mod reconstructs
    # (hrace/demos.as RACE_DemoRelPath) matches what the engine writes:
    # SV_DEMO_DIR resolves to "demos/server" when sv_demodir is empty.
    echo "set sv_demodir \"\""
    # Direct-to-API race reporting: the gametype POSTs every finish to the
    # central stats ingest endpoint (racelog.as -> RS_ApiReportRace native).
    if [ -n "${INGEST_URL}" ]; then
        echo "set rs_api_url \"${INGEST_URL}\""
        echo "set rs_api_version \"${VERSION_NAME}\""
        [ -n "${INGEST_TOKEN}" ] && echo "set rs_api_token \"${INGEST_TOKEN}\""
        # Live top-scores queries hit the same API host (hrace/apitop.as):
        # in-game `top`, HUD record lines and record announcements then track
        # the central database, not just this server's local files.
        echo "set rs_api_top_url \"${INGEST_URL%/api/ingest}/api/game/topscores\""
        # Replay feature: WR ghost upload (browser viewer) + the in-game WR
        # ghost racer's fetch (hrace/demos.as + hrace/ghostbot.as). Same host.
        echo "set rs_api_ghost_url \"${INGEST_URL%/api/ingest}/api/ingest/ghost\""
        echo "set rs_wr_ghost_url \"${INGEST_URL%/api/ingest}/api/game/ghost\""
        # In-game /flag command target (hrace/commands.as Cmd_Flag). Same host.
        echo "set rs_api_flag_url \"${INGEST_URL%/api/ingest}/api/game/flag\""
        # Live map blocklist (hrace/blockedmaps.as): the gametype polls this
        # every ~30s so a map blocked in the web admin leaves the vote pool
        # without a restart. Same list the g_maplist build above already drops.
        echo "set rs_api_blocked_url \"${INGEST_URL%/api/ingest}/api/game/blocked-maps\""
        # Generated-map sync (hrace/blockedmaps.as): with this server's token,
        # the same poll goes here instead and also confirms which freshly
        # published generated maps sv_mapscan has loaded, so their pages on the
        # site can say "on the servers". Falls back to the list above on error.
        echo "set rs_api_mapsync_url \"${INGEST_URL%/api/ingest}/api/game/map-sync\""
        # Per-map weapon table (hrace/mapweapons.as): the gametype polls this so
        # `callvote randmap rl` / `randmap strafe` filters the vote pool by what
        # a map plays like. Static between map re-scans, so it refreshes rarely.
        # Empty url = feature off (weapon votes report no matches).
        echo "set rs_api_mapweapons_url \"${INGEST_URL%/api/ingest}/api/game/map-weapons\""
        # Live MOTD (hrace/motd.as): the gametype polls this every ~60s and
        # feeds sv_MOTDString, so the message admins edit at /admin/motd shows
        # to connecting players without a restart. Until the first successful
        # fetch the server.cfg default applies.
        echo "set rs_api_motd_url \"${INGEST_URL%/api/ingest}/api/game/motd\""
        # Rotating in-game announcements (hrace/announcement.as): the gametype
        # polls this every ~60s and broadcasts one message every
        # rs_announce_interval seconds (default 600). Editable live at
        # /admin/announcements. Empty url = no-op (no announcements broadcast).
        echo "set rs_api_announce_url \"${INGEST_URL%/api/ingest}/api/game/announcements\""
        # Live per-map global ranks (hrace/ranks.as): the gametype polls this
        # every ~60s and shows each connected player's true rank in the
        # scoreboard "Pos" column - including players ranked past the local
        # top-50 board. Empty url = no-op (scoreboard falls back to the local
        # top-50 board position).
        echo "set rs_api_ranks_url \"${INGEST_URL%/api/ingest}/api/game/ranks\""
        # Per-player PB on join (hrace/playerrecord.as): the gametype fetches each
        # joining player's own record for the current map - rank, time AND
        # checkpoint splits - so their scoreboard Pos/time shows and the live
        # per-checkpoint comparison is ready even when they are ranked past the
        # local top-50 board. Empty url = no-op (falls back to the top-50 seed).
        echo "set rs_api_player_record_url \"${INGEST_URL%/api/ingest}/api/game/player-record\""
        # Persistent saved START per player (hrace/savedstarts.as): the GET fetch
        # pulls a joining player's saved start(s) so they spawn where they left
        # off; the POST persists /savestart (and clears on /clearstart). Empty
        # urls = feature off (no /savestart, no restore-on-join).
        echo "set rs_api_savedstart_get_url \"${INGEST_URL%/api/ingest}/api/game/saved-start\""
        echo "set rs_api_savedstart_post_url \"${INGEST_URL%/api/ingest}/api/ingest/saved-start\""
        # Recently-played maps (hrace/lastmaps.as): the gametype polls this ~60s
        # so the in-game /lastmaps command shows the last maps played across the
        # network from a cached list. Empty url = command reports unavailable.
        echo "set rs_api_lastmaps_url \"${INGEST_URL%/api/ingest}/api/game/last-maps\""
        # Achievement announcements (hrace/awards.as): each player slot polls the
        # central award log and pops "Achievement unlocked" for fresh rows (the
        # web evaluates awards after ingests, so the popup lags the earning
        # finish by up to ~poll interval + debounce). Empty url = site-only awards.
        echo "set rs_api_awards_url \"${INGEST_URL%/api/ingest}/api/game/awards\""
        # Tournaments (hrace/tournament.as). Two urls: the shared feed the
        # gametype polls ~60s for the current/next tournament and its map pool
        # (drives /tournament, /tmaps and `callvote tourneymap`), and the
        # server-token-authed POST a player's "/tournament <code>" redeems
        # through. Empty urls = the commands report the feature as unavailable.
        # While a tournament is LIVE the feed also tells the box so, and it
        # announces it: to each player shortly after they join, to everyone the
        # moment one starts, then every rs_tourney_announce_interval seconds
        # (default 600, archived; below 60 = rotation off).
        echo "set rs_api_tourney_url \"${INGEST_URL%/api/ingest}/api/game/tournament\""
        echo "set rs_api_tourney_join_url \"${INGEST_URL%/api/ingest}/api/game/tournament/join\""
        # Concluded 1v1 duels (hrace/duel.as): one POST when a duel ends, so
        # the match-up and its result show on both players' profiles. Empty url
        # = duels still work in-game, they are just never recorded.
        echo "set rs_api_duel_url \"${INGEST_URL%/api/ingest}/api/game/duel\""
        # Finished runs on the meta map (hrace/metamap.as). Its own endpoint,
        # never /api/ingest: a time on a course dealt from a seed a minute ago
        # belongs on the seed board beside that seed, not on a leaderboard
        # pooling thousands of different courses. Empty url = random_map still
        # plays, the times are just never kept.
        echo "set rs_api_random_url \"${INGEST_URL%/api/ingest}/api/game/random\""
    fi
    # Cross-server player mirroring: the gametype reads these and drives the
    # RS_Mirror* natives (hrace/mirror.as). Empty peers = feature off.
    if [ -n "${MIRROR_PEERS}" ]; then
        echo "set rs_mirror_tag \"${MIRROR_TAG}\""
        echo "set rs_mirror_port \"${MIRROR_PORT}\""
        echo "set rs_mirror_peers \"${MIRROR_PEERS}\""
        [ -n "${MIRROR_SECRET}" ] && echo "set rs_mirror_secret \"${MIRROR_SECRET}\""
    fi
    # In-game server hopping (/servers, /hop) - hrace/serverhop.as. Off unless both
    # the list and this box's game resolved (game auto-derived from the tag above).
    if [ -n "${HOP_SERVERS}" ] && [ -n "${HOP_GAME}" ]; then
        echo "set rs_hop_servers \"${HOP_SERVERS}\""
        echo "set rs_hop_game \"${HOP_GAME}\""
    fi
} > "${ENV_CFG}"

# --- Assemble launch arguments ------------------------------------------------
set -- \
    +set fs_basepath "${WARSOW_DIR}" \
    +set fs_usehomedir 0 \
    +set fs_game "${FS_GAME}" \
    +set dedicated 1 \
    +set sv_http 0 \
    +set sv_autoUpdate 0 \
    +set sv_port "${SV_PORT}" \
    +exec configs/server/server.cfg \
    +exec configs/server/env.cfg

[ -n "${EXTRA_ARGS}" ] && set -- "$@" ${EXTRA_ARGS}
# NOTE: `+map` is deliberately NOT baked into "$@" here. It is appended per
# launch inside the restart loop, because the whole point of the crash guard is
# that the boot map can change between relaunches. Baking it in above the loop
# is what made a bad boot map an unbreakable 5-second bootloop.

# --- Console log shipping (optional) ----------------------------------------
# When enabled, the engine's stdout/stderr is redirected into a FIFO that a
# background drainer echoes back to OUR stdout (so `docker logs` is unchanged)
# and batches to POST /api/ingest/log. The engine still launches as its own PID
# ($server_pid via a plain `>` redirect, NOT a pipeline), so the TERM trap +
# restart-loop `wait` keep targeting the engine directly.
#
# SAFETY: log shipping must never be able to stall or wedge the game server.
# Two properties guarantee that:
#  1. The parent holds the FIFO open read-write on fd 9 for the whole container
#     lifetime (O_RDWR on a FIFO never blocks on Linux). So a reader is ALWAYS
#     present — the engine's `> FIFO` open never blocks and its writes never get
#     EPIPE, even if the drainer momentarily isn't running — and a writer is
#     always present, so the drainer never sees EOF between engine restarts.
#  2. The HTTP POST is detached (backgrounded), so a slow/hung ingest endpoint
#     can never back-pressure the read loop and fill the pipe behind the engine.
# The drainer is also supervised (respawned) so draining always resumes.
LOG_INGEST_URL=""
CONSOLE_FIFO=""
SHIPPER_PID=""
HEARTBEAT_PID=""
# US = 0x1f: a control-char sentinel the heartbeat injects to force a periodic
# flush (portable time-based flush without dash-unsupported `read -t`).
SENTINEL="$(printf '\037')"
_ship_buf=""
_ship_n=0
_ship_flush() {
    [ "${_ship_n}" -gt 0 ] || return 0
    # Shipping is optional; the FIFO is not (the crash guard taps it too).
    [ -n "${LOG_INGEST_URL}" ] || { _ship_buf=""; _ship_n=0; return 0; }
    # Detach the POST so the read loop keeps draining the FIFO while curl runs
    # (a synchronous curl could fill the pipe and stall the engine). curl bounds
    # itself with --max-time; failures are ignored (best-effort logs).
    #
    # The nesting is deliberate: the OUTER subshell runs in the FOREGROUND and the
    # curl is backgrounded INSIDE it. Backgrounding the curl directly from here
    # leaks a zombie per flush forever. log_shipper's loop is built entirely from
    # builtins (read, printf, arithmetic), so it never forks and never calls
    # waitpid -- and dash keeps a finished background job as a zombie until
    # something waits. US Warsow held 5,624 of them after 18h uptime (~5/min,
    # bounded only by the 5am restart cron). Here the shell waits for the outer
    # subshell (which exits immediately), and that wait reaps any pending zombies;
    # the curl is orphaned to PID 1, whose `wait "${server_pid}"` reaps it in turn.
    (
        printf '%s' "${_ship_buf}" | curl -fsS --max-time 6 -X POST \
            -H "Authorization: Bearer ${INGEST_TOKEN}" \
            -H "Content-Type: text/plain" \
            --data-binary @- "${LOG_INGEST_URL}" >/dev/null 2>&1 || true &
    )
    _ship_buf=""
    _ship_n=0
}
log_shipper() {
    while IFS= read -r _line; do
        if [ "${_line}" = "${SENTINEL}" ]; then
            _ship_flush
            continue
        fi
        printf '%s\n' "${_line}"            # keep docker logs intact
        # Bad-map attribution. BUILTIN-ONLY -- this loop never forks, so it never
        # reaps, and one fork per line is one zombie per line (see above).
        cg_scan_line "${_line}"
        _ship_buf="${_ship_buf}${_line}
"
        _ship_n=$((_ship_n + 1))
        [ "${_ship_n}" -ge "${LOG_BATCH_LINES}" ] && _ship_flush
    done
    _ship_flush                              # drain if the read fd ever closes
}

if [ "${LOG_SHIP}" != "0" ] && [ -n "${INGEST_URL}" ] && [ -n "${INGEST_TOKEN}" ]; then
    LOG_INGEST_URL="${INGEST_URL%/api/ingest}/api/ingest/log"
fi
# The FIFO is no longer only about shipping: the crash guard taps the same
# stream for the engine's `SpawnServer: <map>` line, which is how a failed load
# gets attributed to a map. So it comes up whenever EITHER consumer wants it,
# and an agent-tier box with no ingest credentials still gets crash recovery.
if [ -n "${LOG_INGEST_URL}" ] || [ "${CG_ENABLED}" = "1" ]; then
    CONSOLE_FIFO="$(mktemp -u "${TMPDIR:-/tmp}/wsw-console.XXXXXX")"
    if mkfifo "${CONSOLE_FIFO}" 2>/dev/null; then
        if [ -n "${LOG_INGEST_URL}" ]; then
            echo ">> shipping console logs to ${LOG_INGEST_URL}"
        else
            echo ">> console tap active for the crash guard (log shipping off)"
        fi
        # Hold BOTH ends open for the whole lifetime (see SAFETY above).
        exec 9<> "${CONSOLE_FIFO}"
        # Supervised drainer: reads via the inherited fd 9, respawned if it ever
        # dies so draining (and thus the engine's back-pressure relief) resumes.
        ( while true; do log_shipper <&9; sleep 1; done ) &
        SHIPPER_PID=$!
        # Periodic flush: inject the sentinel every LOG_FLUSH_SECS so a quiet
        # server still ships its last lines promptly. Only needed when something
        # is actually being shipped — the crash-guard tap acts on each line as it
        # arrives and has nothing to flush.
        if [ -n "${LOG_INGEST_URL}" ]; then
            ( while true; do sleep "${LOG_FLUSH_SECS}"; printf '%s\n' "${SENTINEL}" >&9 2>/dev/null || exit 0; done ) &
            HEARTBEAT_PID=$!
        fi
    else
        echo ">> WARNING: could not create console FIFO; log shipping disabled" >&2
        CONSOLE_FIFO=""
    fi
fi

# --- Restart loop -----------------------------------------------------------
# The engine runs as a background child with its PID recorded so the TERM
# trap can FORWARD the signal: this script is PID 1, and without forwarding,
# `docker stop` would TERM only the shell — the engine never shuts down
# cleanly (no final topscores write, no rs_api queue drain) and gets
# SIGKILLed when the grace period expires.
server_pid=""
# Where the engine's PID is published for the healthcheck watchdog; keep in step
# with the ENGINE_PIDFILE gamehealth.sh reads.
ENGINE_PIDFILE="${ENGINE_PIDFILE:-/tmp/engine.pid}"
shutdown() {
    echo "Shutting down."
    rm -f "${ENGINE_PIDFILE}" 2>/dev/null || true
    if [ -n "${server_pid}" ]; then
        kill -TERM "${server_pid}" 2>/dev/null || true
        wait "${server_pid}" 2>/dev/null || true
    fi
    # Stop log shipping WITHOUT blocking the container's stop grace: just kill
    # the heartbeat + drainer and exit. Any in-flight POST is a detached curl
    # bounded by --max-time; the last partial batch may be dropped (best-effort
    # logs). We deliberately do NOT `wait` here — the heartbeat's `sleep`
    # grandchild keeps a copy of fd 9, so waiting for the drainer to reach EOF
    # could hang up to LOG_FLUSH_SECS and blow past the 10s stop grace.
    [ -n "${HEARTBEAT_PID}" ] && kill "${HEARTBEAT_PID}" 2>/dev/null || true
    [ -n "${SHIPPER_PID}" ] && kill "${SHIPPER_PID}" 2>/dev/null || true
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
    # Re-decided per launch: a crash caused by the store vanishing mid-map
    # relaunches onto the snapshot, and the next relaunch returns to the store
    # once it answers again.
    store="$(pick_map_store)"
    launched_at="$(date +%s)"
    echo ">> launching wsw_server.x86_64 $* +set fs_cdpath '${store}' +map ${boot_map}"
    # Force line-buffered stdout/stderr. In a detached container the engine's
    # stdout is a pipe, so glibc block-buffers it and `docker logs` looks frozen
    # mid-startup. stdbuf keeps output flowing even if no TTY is allocated.
    # With shipping on, redirect stdout+stderr into the FIFO (a plain `>` so $!
    # is still the engine); the background shipper echoes it back to docker logs.
    if [ -n "${CONSOLE_FIFO}" ]; then
        stdbuf -oL -eL "${WARSOW_DIR}/wsw_server.x86_64" "$@" +set fs_cdpath "${store}" +map "${boot_map}" > "${CONSOLE_FIFO}" 2>&1 &
    else
        stdbuf -oL -eL "${WARSOW_DIR}/wsw_server.x86_64" "$@" +set fs_cdpath "${store}" +map "${boot_map}" &
    fi
    server_pid=$!
    # Publish the PID for gamehealth.sh (the Docker healthcheck): when the engine
    # wedges — alive but answering nothing — the watchdog signals THIS pid to
    # force a relaunch through the loop below. It must be the engine's own pid,
    # never this script's: the kernel discards in-namespace signals to PID 1.
    echo "${server_pid}" > "${ENGINE_PIDFILE}" 2>/dev/null || true
    # Capture the status instead of discarding it: a clean quit (0), a watchdog
    # SIGTERM (143), a Sys_Error (1) and a SIGABRT (134) used to be
    # indistinguishable here, which is half the reason a bootloop was invisible.
    # `|| status=$?` is required under `set -e` — a bare failing `wait` aborts.
    status=0
    wait "${server_pid}" || status=$?
    server_pid=""
    rm -f "${ENGINE_PIDFILE}" 2>/dev/null || true
    ran=$(( $(date +%s) - launched_at ))
    echo ">> server exited (status ${status}) after ${ran}s"
    cg_verdict "${status}" "${ran}"
    # Refresh the pak/demo share only after a run long enough to have produced
    # anything. This used to be unconditional at the TOP of the loop, which meant
    # a 5-second crash loop re-stat'd the whole 4,000+ pk3 mirror twelve times a
    # minute — the supervisor actively harming the box it was nursing. Container
    # startup already did the initial export above.
    if [ "${ran}" -ge "${CG_HEALTHY_SECS:-90}" ]; then
        export_pakshare
    fi
    cg_sleep
done
