#!/usr/bin/env bash
# rcon-firewall.sh — refuse rcon datagrams on the game port from anywhere but
# the WireGuard tunnel (or an explicit allow-list).
#
# Why: Quake-style rcon is ONE cleartext, replayable UDP datagram,
#   \xff\xff\xff\xff rcon <password> <command>
# so a password that ever crosses the public internet is a password an
# on-path observer can replay. The web app now sends rcon to a server's
# `rcon_address` (the WireGuard address, `node admin.js rcon-address`), where
# WireGuard encrypts it. This script makes the PUBLIC side refuse the verb, so
# a leaked/guessed password is useless from outside, and a misconfigured sender
# fails loudly instead of silently leaking.
#
# Players are unaffected: normal gameplay packets, getstatus/getinfo and
# connect handshakes never contain the `rcon` verb.
#
# Docker publishes the port via NAT, which skips ufw's INPUT chain, so the rule
# goes in DOCKER-USER (evaluated for published ports, before Docker's own rules).
#
#   sudo scripts/rcon-firewall.sh                   # allow 10.66.0.1 (EU, via WG)
#   ALLOW="10.66.0.1 203.0.113.9" sudo scripts/rcon-firewall.sh
#   sudo scripts/rcon-firewall.sh --remove
#
# Idempotent. Run on EVERY game box, from a boot-time unit (Docker recreates
# its chains on restart; see systemd/racesow-rcon-firewall.service).
set -euo pipefail

PORTS="${PORTS:-44400}"            # game UDP port(s); Warfork nodes: add theirs
ALLOW="${ALLOW:-10.66.0.1}"        # sources that MAY send rcon (the WG peer)
CHAIN="RACESOW-RCON"

[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 1; }
command -v iptables >/dev/null || { echo "iptables not found" >&2; exit 1; }

remove() {
  iptables -D DOCKER-USER -j "$CHAIN" 2>/dev/null || true
  iptables -F "$CHAIN" 2>/dev/null || true
  iptables -X "$CHAIN" 2>/dev/null || true
}
remove
[ "${1:-}" = "--remove" ] && { echo "rcon firewall removed"; exit 0; }

iptables -N DOCKER-USER 2>/dev/null || true
iptables -N "$CHAIN"
for src in $ALLOW; do iptables -A "$CHAIN" -s "$src" -j RETURN; done
# 0xffffffff "rcon " at the start of the UDP payload (IP header 20 + UDP 8 = 28).
for port in $PORTS; do
  iptables -A "$CHAIN" -p udp --dport "$port" \
    -m string --algo bm --from 28 --to 40 --hex-string '|ffffffff72636f6e20|' \
    -j DROP
done
iptables -A "$CHAIN" -j RETURN
iptables -I DOCKER-USER 1 -j "$CHAIN"
echo "rcon refused on udp/${PORTS// /,} except from: ${ALLOW}"
