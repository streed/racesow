#!/usr/bin/env bash
# ingest-demos.sh — turn client demos dropped in the SFTP quarantine into
# attributed records. For each *.wdz20 a trusted uploader put in
# server/sftp-uploads/<user>/incoming/ this:
#   1. ClamAV-scans it (same caps as scripts/scan-paks.sh; infected -> quarantine),
#   2. parses it with web/demo-meta.mjs in a node container to recover
#      {map, runner, finish time} and POSTs a `wr_demo` pointer to the stats
#      ingest API (INGEST_URL) with this box's INGEST_TOKEN — reusing the exact
#      player/map/time attribution path the game module uses for SERVER demos,
#   3. stages the file under a canonical "<map>/<map>_<clean>_<MM-SS-mmm>.wdz20"
#      name (server-demo shape, passes the web's validDemoPath) and, if
#      DEMO_DELIVER_DEST is set, rsyncs it into the served demos tree so the
#      site's download link resolves.
#
# Runs as root (it moves files owned by the SFTP jail user, uid 1500, and talks
# to Docker). Driven every couple of minutes by systemd/racesow-demo-ingest.timer,
# or run by hand. Idempotent + single-instance (flock).
#
# Attribution works as soon as INGEST_URL/INGEST_TOKEN are set. File DELIVERY to
# the served tree is a separate, optional step (DEMO_DELIVER_DEST) because the
# website serves demos from one host (DEMO_BASE_URL) — see server/sftp/README.md.
#
# Hardening knobs (all env, all optional):
#   DEMO_MAX_BYTES          refuse uploads bigger than this (default 50 MiB). Measured on the
#                           bytes actually read through the nofollow descriptor, so a sparse
#                           file (huge apparent size, 0 blocks) cannot fill the disk. A
#                           too-big file can never be accepted, so it is deleted, not kept.
#   DEMO_REJECTED_KEEP_DAYS prune .rejected after N days (default 14; 0 = keep forever).
#   DEMO_PROMOTED_KEEP_DAYS prune .promoted after N days (default 30; 0 = keep forever).
#                           NOTE: when DEMO_DELIVER_DEST is unset, .promoted is the ONLY copy
#                           of an accepted demo - set this to 0 (or deliver) if you rely on it.
#   DEMO_REAP_MIN           delete anything in an incoming dir that is not a top-level regular
#                           *.wdz20/*.wd (symlinks, fifos, subdirs, junk) once it is this many
#                           minutes old (default 60; 0 = never).
#   DEMO_PARSE_TIMEOUT      seconds the parse container may run (default 120); a timeout is
#                           logged and the upload is left for the next run.
set -euo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"

UPLOAD_ROOT="${DEMO_UPLOAD_ROOT:-${REPO_ROOT}/server/sftp-uploads}"
PROMOTED="${DEMO_PROMOTED_DIR:-${UPLOAD_ROOT}/.promoted}"   # canonically-named, ready to serve
REJECTED="${DEMO_REJECTED_DIR:-${UPLOAD_ROOT}/.rejected}"   # unparseable uploads
QUARANTINE="${QUARANTINE:-${REPO_ROOT}/quarantine}"         # shared with scan-paks.sh
LOG="${DEMO_INGEST_LOG:-${REPO_ROOT}/demo-ingest.log}"
NODE_IMAGE="${DEMO_NODE_IMAGE:-node:20-alpine}"
MIN_AGE_SEC="${DEMO_MIN_AGE_SEC:-20}"                       # ignore files still uploading
DELIVER_DEST="${DEMO_DELIVER_DEST:-}"                       # e.g. ubuntu@eu...:racesow/server/demos/server
MAX_BYTES="${DEMO_MAX_BYTES:-52428800}"                     # 50 MiB
REJECTED_KEEP_DAYS="${DEMO_REJECTED_KEEP_DAYS:-14}"
PROMOTED_KEEP_DAYS="${DEMO_PROMOTED_KEEP_DAYS:-30}"
REAP_MIN="${DEMO_REAP_MIN:-60}"
PARSE_TIMEOUT="${DEMO_PARSE_TIMEOUT:-120}"
export DEMO_INGEST_VERSION="${DEMO_INGEST_VERSION:-client}"

# INGEST_URL / INGEST_TOKEN come from the env (systemd EnvironmentFile=.env) or,
# for a hand run, from the repo-root .env the agent compose already uses.
if [ -z "${INGEST_URL:-}" ] || [ -z "${INGEST_TOKEN:-}" ]; then
  [ -f "${REPO_ROOT}/.env" ] && { set -a; . "${REPO_ROOT}/.env"; set +a; }
fi

say() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" | tee -a "${LOG}"; }
# Uploader-controlled text (names, parser REASON) goes through q() before say, so a
# newline/escape sequence in it cannot forge a log line.
q() { printf '%q' "$1"; }

command -v docker >/dev/null 2>&1 || { echo "docker not found" >&2; exit 3; }
if [ -z "${INGEST_URL:-}" ] || [ -z "${INGEST_TOKEN:-}" ]; then
  say "INGEST_URL/INGEST_TOKEN unset — cannot attribute demos; aborting"
  exit 3
fi

# Single instance: a slow node pull / big scan must not overlap the next tick.
exec 9>"${REPO_ROOT}/.demo-ingest.lock"
flock -n 9 || { echo "another ingest run is in progress"; exit 0; }

mkdir -p "${PROMOTED}" "${REJECTED}" "${QUARANTINE}"
have_clam=0; command -v clamscan >/dev/null 2>&1 && have_clam=1

# The private copy is always removed, however we leave (error, signal, normal end).
stage_dir=""
cleanup_stage() { [ -n "${stage_dir}" ] && rm -rf -- "${stage_dir}"; stage_dir=""; return 0; }
trap cleanup_stage EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Age-based pruning of what we keep. 0 disables. Emptied per-map subdirs go too.
prune() { # dir days
  [ -d "$1" ] && [ "$2" -gt 0 ] 2>/dev/null || return 0
  find "$1" -type f -mtime "+$2" -delete 2>/dev/null || true
  find "$1" -mindepth 1 -type d -empty -delete 2>/dev/null || true
}
prune "${REJECTED}" "${REJECTED_KEEP_DAYS}"
prune "${PROMOTED}" "${PROMOTED_KEEP_DAYS}"

shopt -s nullglob
for dir in "${UPLOAD_ROOT}"/*/incoming; do
  [ -d "${dir}" ] || continue
  # Reap non-demo leftovers (symlinks, fifos, subdirs, odd names, stale junk). find never
  # follows links; -delete unlinks a symlink itself. Log a count, never the names.
  if [ "${REAP_MIN}" -gt 0 ] 2>/dev/null; then
    reaped="$(find "${dir}" -xdev -mindepth 1 -mmin "+${REAP_MIN}" \
        -not \( -type f \( -iname '*.wdz20' -o -iname '*.wd' \) -not -path "${dir}/*/*" \) \
        -printf . -delete 2>/dev/null | wc -c || true)"
    [ "${reaped:-0}" -gt 0 ] && say "reaped ${reaped} stale non-demo entries from $(q "${dir}")"
  fi
  # -not -newermt selects files last modified >= MIN_AGE_SEC ago (upload settled).
  while IFS= read -r -d '' f; do
    base="$(basename "${f}")"
    say "processing $(q "${f}") ($(stat -c %s "${f}" 2>/dev/null || echo '?') bytes)"

    # 0) Take a private copy FIRST. The uploader owns ${dir}, so between `find -type f`
    #    and the mv/rsync below (seconds, across clamscan and a docker run) it can
    #    rename() a symlink over this name; this script runs as root and would then
    #    scan, parse, stage and deliver whatever the link points at (e.g. an .env).
    #    `dd iflag=nofollow` refuses a symlink at open time, and everything after
    #    this point works on the root-owned copy, never on the uploader's path.
    stage_dir="$(mktemp -d "${TMPDIR:-/var/tmp}/ingest-demo.XXXXXX")"
    chmod 0755 "${stage_dir}"   # the parse container runs as uid 1000 and mounts this read-only
    staged="${stage_dir}/${base}"
    orig="${f}"

    # Size cap, authoritative on the bytes read through the nofollow descriptor (a sparse
    # file reads as zeros and is cut off at the cap). The find is only a cheap early-out.
    # dd gets SIGPIPE/EPIPE when head stops reading, so dd's status alone cannot tell "too
    # big" from "unreadable": judge by how much we ended up with.
    big=0
    if [ -n "$(find "${f}" -maxdepth 0 -type f -size "+${MAX_BYTES}c" 2>/dev/null)" ]; then
      big=1
    else
      set +e
      dd if="${f}" iflag=nofollow bs=1M status=none 2>/dev/null \
        | head -c "$((MAX_BYTES + 1))" > "${staged}"
      ddrc="${PIPESTATUS[0]}"
      set -e
      got="$(stat -c %s "${staged}" 2>/dev/null || echo 0)"
      if [ "${got}" -gt "${MAX_BYTES}" ]; then
        big=1
      elif [ "${ddrc}" != 0 ]; then
        say "skipping $(q "${base}"): unreadable or not a regular file (symlink swap?)"
        cleanup_stage
        continue
      fi
    fi
    if [ "${big}" = 1 ]; then
      say "refusing $(q "${base}"): larger than DEMO_MAX_BYTES=${MAX_BYTES}; deleted"
      rm -f -- "${orig}"
      cleanup_stage
      continue
    fi
    chmod 0644 "${staged}"
    f="${staged}"
    # Whatever happens next, the uploader's original is consumed or retried by name
    # and the private copy is always cleaned up (also by the EXIT trap).

    # 1) Antivirus. --move sends an infected file to the quarantine dir itself.
    if [ "${have_clam}" = 1 ]; then
      set +e
      cout="$(clamscan --no-summary --infected \
        --max-filesize=2000M --max-scansize=2000M --max-files=500000 \
        --max-recursion=32 --max-scantime=0 \
        --move="${QUARANTINE}" "${f}" 2>&1)"
      crc=$?
      set -e
      [ -n "${cout}" ] && say "clamscan: $(q "${cout}")"   # its output carries the upload's name
      [ "${crc}" = 1 ] && { say "!! INFECTED $(q "${base}") -> ${QUARANTINE}"; rm -f -- "${orig}"; cleanup_stage; continue; }
      [ "${crc}" != 0 ] && { say "clamscan error rc=${crc} on $(q "${base}") — leaving for retry"; cleanup_stage; continue; }
    else
      say "note: clamscan not installed — AV skipped (apt install clamav)"
    fi

    # 2) Parse + attribute. The node container reads the demo (RO mount), recovers
    #    map/runner/time and POSTs the wr_demo pointer; it prints STATUS/RELPATH.
    cname="ingest-demo-$$-${RANDOM}"
    errf="${stage_dir}.err"
    set +e
    out="$(timeout "${PARSE_TIMEOUT}" docker run --rm --name "${cname}" \
        --cap-drop ALL --security-opt no-new-privileges --user 1000:1000 \
        --memory 512m --memory-swap 512m --cpus 1 --pids-limit 64 \
        --read-only --tmpfs /tmp:rw,size=16m \
        -e INGEST_URL -e INGEST_TOKEN -e DEMO_INGEST_VERSION \
        -v "${REPO_ROOT}/web":/web:ro -v "${stage_dir}":/data:ro \
        "${NODE_IMAGE}" node /web/demo-meta.mjs --ingest "/data/${base}" 2>"${errf}" </dev/null)"
    drc=$?
    set -e
    # Killing the docker CLI does not stop the container: remove it by name.
    [ "${drc}" = 124 ] && docker rm -f "${cname}" >/dev/null 2>&1
    # Parser stderr can echo demo contents/names: log it escaped and bounded.
    [ -s "${errf}" ] && say "parser stderr: $(q "$(head -c 2000 "${errf}")")"
    rm -f -- "${errf}"
    status="$(printf '%s\n' "${out}" | sed -n 's/^STATUS=//p' | head -1)"
    relpath="$(printf '%s\n' "${out}" | sed -n 's/^RELPATH=//p' | head -1)"
    http="$(printf '%s\n' "${out}" | sed -n 's/^HTTP=//p' | head -1)"
    reason="$(printf '%s\n' "${out}" | sed -n 's/^REASON=//p' | head -1)"
    # An ingest-API 4xx means the demo can never be accepted as-is: reject, don't retry
    # forever. 408/425/429 are transient. 5xx, network errors and empty output retry.
    if [ "${drc}" = 124 ]; then
      status="timeout"
    elif [ "${status}" != ok ] && [ "${status}" != reject ]; then
      case "${http}" in
        408|425|429) ;;
        4[0-9][0-9]) status="reject"; reason="${reason:-ingest API returned HTTP ${http}}" ;;
      esac
    fi

    case "${status}" in
      ok)
        say "attributed $(q "${base}") -> $(q "${relpath}")"
        # 3) Stage under the canonical served name.
        # The path comes from the demo's own (unsigned) metadata. The web re-validates it,
        # but this runs as root, so refuse anything but <seg>/<seg>.<ext> locally too.
        if ! printf '%s' "${relpath}" | grep -qE '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\.(wdz20|wfdz22)$' \
           || case "${relpath}" in *..*) true;; *) false;; esac; then
          say "refusing unsafe relpath from parser: $(q "${relpath}")"
          cleanup_stage; continue
        fi
        map="${relpath%%/*}"; canon="${relpath##*/}"
        mkdir -p "${PROMOTED}/${map}"
        mv -f "${f}" "${PROMOTED}/${map}/${canon}"
        rm -f -- "${orig}"
        # 4) Optional delivery to the served demos tree (where DEMO_BASE_URL serves).
        if [ -n "${DELIVER_DEST}" ]; then
          if rsync -rt --no-links --mkpath "${PROMOTED}/${map}/${canon}" "${DELIVER_DEST}/${map}/" >>"${LOG}" 2>&1; then
            say "delivered ${relpath} -> ${DELIVER_DEST}"
          else
            say "WARN delivery failed for ${relpath} (staged at ${PROMOTED}/${map}/${canon})"
          fi
        else
          say "note: DEMO_DELIVER_DEST unset — staged only (download link 404s until delivered)"
        fi
        ;;
      reject)
        mv -f "${f}" "${REJECTED}/${base}"
        rm -f -- "${orig}"
        say "rejected $(q "${base}"): $(q "${reason:-invalid race demo}")"
        ;;
      timeout)
        say "parse of $(q "${base}") timed out after ${PARSE_TIMEOUT}s — leaving for retry"
        ;;
      *)
        say "ingest error for $(q "${base}") (status=$(q "${status:-none}") http=$(q "${http:-}")) — leaving for retry"
        ;;
    esac
    cleanup_stage
  done < <(find "${dir}" -maxdepth 1 -type f \( -iname '*.wdz20' -o -iname '*.wd' \) \
             -not -newermt "-${MIN_AGE_SEC} seconds" -print0)
done
shopt -u nullglob
exit 0
