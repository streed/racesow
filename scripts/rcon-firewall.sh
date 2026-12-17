#!/usr/bin/env bash
# rcon-firewall.sh — refuse rcon datagrams on the game port(s) from anywhere
# but the WireGuard tunnel (or an explicit allow-list).   *** STOPGAP ***
#
# Why: Quake-style rcon is ONE cleartext, replayable UDP datagram,
#   \xff\xff\xff\xff rcon <password> <command>
# so a password that ever crosses the public internet is a password an
# on-path observer can replay (and an off-path one can guess at). The web app
# sends rcon to a server's `rcon_address` (the WireGuard address,
# `node admin.js rcon-address`), where WireGuard encrypts it. This script makes
# the PUBLIC side refuse the verb.
#
# THIS IS A PATTERN FILTER, NOT A FIX. The real fix is engine-side (an rcon
# source allow-list in SV_RemoteCommand, or binding rcon to the tunnel); see
# docs/rcon-over-wireguard.md. Everything below is an attempt to make the
# stopgap hard to walk around, not a guarantee.
#
# What the engine accepts (sv_oob.c SV_ConnectionlessPacket, cmd.c
# Cmd_TokenizeString, q_shared.c COM_ParseExt2_r): after the ff ff ff ff
# marker it reads ONE line (stops at \0 or \n), skips every byte <= 0x20,
# skips /* ... */ and // comments, strips double quotes from a quoted token,
# then strcmp()s token 0 against "rcon". So all of these run rcon:
#   ff ff ff ff ' rcon PW cmd'     leading space / tab / \x01..\x1f
#   ff ff ff ff 'rcon\tPW cmd'     any whitespace after the verb
#   ff ff ff ff '/*x*/rcon PW cmd' comment before the verb (any length)
#   ff ff ff ff '"rcon" PW cmd'    quoted verb
# There are no escapes, so the bytes r c o n are ALWAYS contiguous in the
# datagram. strcmp is case-sensitive: "RCON"/"Rcon" are never executed, so we
# only match lowercase. Hence the rule: "the datagram is connectionless
# (starts ff ff ff ff) AND contains `rcon` anywhere after the UDP header".
#
# Why anchor with u32 instead of a fixed offset: `-m string --from 28` assumes
# a 20-byte IPv4 header. IP options (IHL 6..15) shift the payload, so the
# marker is located IHL-relative: u32 "0>>22&0x3C@8" = the 32-bit word at
# (IHL*4 + 8), i.e. the first 4 UDP payload bytes. Normal netchan game
# datagrams never start ff ff ff ff, so in-game traffic is never string-
# scanned. The string search then covers 28..65535 (anywhere in the packet).
#
# Fragments: the datagram is reassembled by nf_conntrack/nf_defrag (loaded by
# Docker) before the filter table sees it, so a payload split across fragments
# is inspected whole. If nf_defrag were absent, a fragmented rcon could evade.
#
# Players keep working: `connect` packets carry a userinfo that may legally
# contain "rcon" (a player named "rconman"). They are exempted by an exact
# ff ff ff ff "connect " prefix, where token 0 is unambiguously "connect".
# getstatus/getinfo/getchallenge never contain the substring.
#
# IPv6: u32 offsets there are from the fixed 40-byte header, so the payload is
# at 48 only if there are no extension headers. Game traffic never uses them,
# so game-port UDP with next-header != UDP (extension headers) is dropped.
#
# Where it hooks (both families): DOCKER-USER (NAT-forwarded published ports)
# and INPUT (docker-proxy / userland-proxy path, and v6 publishes).
#
# *** ALLOW CAVEAT *** Because of the INPUT jump and DOCKER-USER, ANY sender
# not in ALLOW is dropped, including a same-box one: e.g. the EU web container
# sending rcon to the EU game server via the host's public address arrives from
# a docker bridge address (172.x) and WILL be dropped. Before enabling, work out
# how the local admin console reaches the local game server and add that source
# (the docker bridge subnet, or the web container's network) to ALLOW, then
# verify the admin console after applying. Loopback is NOT implicitly allowed.
#
#   sudo scripts/rcon-firewall.sh                   # allow 10.66.0.1 (EU, via WG)
#   ALLOW="10.66.0.1 172.18.0.0/16" sudo scripts/rcon-firewall.sh
#   PORTS="44400" ALLOW6="fd00::1" IPV6=1 sudo scripts/rcon-firewall.sh
#   sudo scripts/rcon-firewall.sh --remove
#
# Env: PORTS  game UDP ports (default "44400 44410": Warsow + Warfork; this
#             matches the published port, so it assumes host port == container
#             port as in the compose files),
#      ALLOW  IPv4 sources/CIDRs allowed to rcon, ALLOW6 same for IPv6 (empty),
#      IPV6   auto (default; only if ip6tables exists) | 0 | 1 (require it).
#
# Idempotent. Run on EVERY game box, from a boot-time unit (see
# systemd/racesow-rcon-firewall.service).
set -euo pipefail

PORTS="${PORTS:-44400 44410}"
ALLOW="${ALLOW:-10.66.0.1}"
ALLOW6="${ALLOW6:-}"
IPV6="${IPV6:-auto}"
CHAIN="RACESOW-RCON"

[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 1; }
command -v iptables >/dev/null || { echo "iptables not found" >&2; exit 1; }

want6=0
case "$IPV6" in
  0) ;;
  1) command -v ip6tables >/dev/null || { echo "IPV6=1 but ip6tables not found" >&2; exit 1; }
     want6=1 ;;
  auto) if command -v ip6tables >/dev/null; then want6=1
        else echo "warning: ip6tables not found, skipping IPv6" >&2; fi ;;
  *) echo "IPV6 must be auto, 0 or 1" >&2; exit 1 ;;
esac

# remove IPT: drop every jump we may have added (loop: duplicates), then the chain.
remove() {
  local ipt="$1" parent
  for parent in DOCKER-USER INPUT; do
    while "$ipt" -D "$parent" -j "$CHAIN" 2>/dev/null; do :; done
  done
  "$ipt" -F "$CHAIN" 2>/dev/null || true
  "$ipt" -X "$CHAIN" 2>/dev/null || true
}
remove iptables
# Always clean v6 too when available, even with IPV6=0, so toggling is safe.
command -v ip6tables >/dev/null && remove ip6tables
[ "${1:-}" = "--remove" ] && { echo "rcon firewall removed"; exit 0; }

# apply IPT FAMILY ALLOWLIST
apply() {
  local ipt="$1" fam="$2" allow="$3" src port
  "$ipt" -N DOCKER-USER 2>/dev/null || true
  "$ipt" -N "$CHAIN"
  for src in $allow; do "$ipt" -A "$CHAIN" -s "$src" -j RETURN; done
  for port in $PORTS; do
    if [ "$fam" = 4 ]; then
      marker='0>>22&0x3C@8=0xFFFFFFFF'
      conn='0>>22&0x3C@8=0xFFFFFFFF && 0>>22&0x3C@12=0x636F6E6E && 0>>22&0x3C@16=0x65637420'
      from=28
    else
      # No extension headers allowed on the game port, so payload is at 48.
      "$ipt" -A "$CHAIN" -p udp --dport "$port" \
        -m u32 ! --u32 "4>>8&0xFF=17" -j DROP
      marker='48=0xFFFFFFFF'
      conn='48=0xFFFFFFFF && 52=0x636F6E6E && 56=0x65637420'
      from=48
    fi
    # exact "connect " exemption (a player named rconman must still connect)
    "$ipt" -A "$CHAIN" -p udp --dport "$port" -m u32 --u32 "$conn" -j RETURN
    # connectionless datagram containing "rcon" anywhere -> drop
    "$ipt" -A "$CHAIN" -p udp --dport "$port" -m u32 --u32 "$marker" \
      -m string --algo bm --from "$from" --to 65535 --string rcon -j DROP
  done
  "$ipt" -A "$CHAIN" -j RETURN
  "$ipt" -I DOCKER-USER 1 -j "$CHAIN"
  "$ipt" -I INPUT 1 -j "$CHAIN"
}
apply iptables 4 "$ALLOW"
[ "$want6" = 1 ] && apply ip6tables 6 "$ALLOW6"
echo "rcon refused on udp/${PORTS// /,} except from: ${ALLOW:-(none)}" \
     "(v6: $([ "$want6" = 1 ] && echo "${ALLOW6:-none allowed}" || echo off))"
