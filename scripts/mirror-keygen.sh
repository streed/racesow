#!/usr/bin/env bash
# mirror-keygen.sh - make one mesh node's Ed25519 identity.
#
#   scripts/mirror-keygen.sh EU-WS
#
# Prints, for the node tagged EU-WS:
#   MIRROR_SIGN_KEY=<64 hex>    PRIVATE seed. Goes ONLY in that node's .env (0600).
#                               Never commit it, never paste it into chat or a ticket.
#   PUBLIC  EU-WS=<64 hex>      Not secret. Every OTHER node lists it in MIRROR_PEER_KEYS.
#
# Needs OpenSSL >= 1.1.1 (Ed25519). The key is generated in memory and not written to disk.
set -euo pipefail
TAG="${1:-}"
[ -n "$TAG" ] || { echo "usage: $0 <MIRROR_TAG of this node>" >&2; exit 2; }
case "$TAG" in *[!A-Za-z0-9_.-]*) echo "tag may use only A-Z a-z 0-9 _ . -" >&2; exit 2;; esac
command -v openssl >/dev/null || { echo "openssl not found" >&2; exit 1; }

der="$(openssl genpkey -algorithm ed25519 -outform DER | xxd -p -c 256)"
# PKCS#8 Ed25519 = 16-byte header + 32-byte seed.
seed="${der: -64}"
pub="$(printf '%s' "$der" | xxd -r -p | openssl pkey -inform DER -pubout -outform DER | xxd -p -c 256)"
pub="${pub: -64}"
[ "${#seed}" -eq 64 ] && [ "${#pub}" -eq 64 ] || { echo "unexpected key size" >&2; exit 1; }

echo "# --- put this in ${TAG}'s own .env (PRIVATE, chmod 600) ---"
echo "MIRROR_SIGN_KEY=${seed}"
echo
echo "# --- give this to every OTHER node (public) ---"
echo "PUBLIC  ${TAG}=${pub}"
