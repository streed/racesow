#!/usr/bin/env bash
# A map name is read from INSIDE a pk3, so it is attacker-shaped. pack_maps must
# drop anything that is not in the map-name allowlist (it would otherwise reach
# `map <name>` and `set g_maplist "..."`), and keep every real-world punctuation.
#   bash server/test/mapscan-names.test.sh
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
cd "$T"; mkdir maps
for n in 'ok_map' 'un-dead!020_3' '4^3' 'gu3#5-stickupkids' 'wc[1]' \
         'x;quit' 'a"b' 'sp ace' '..x' '-bad' 'a$b' 'a%b' 'a*b' 'a|b'; do : > "maps/$n.bsp"; done
command -v zip >/dev/null || { echo "SKIP: needs zip"; exit 0; }
zip -q p.pk3 maps/*
# shellcheck disable=SC1091
. "$HERE/../mapscan-lib.sh"
got="$(pack_maps p.pk3 | sort | tr '\n' ' ')"
want="$(printf '%s\n' 'ok_map' 'un-dead!020_3' '4^3' 'gu3#5-stickupkids' 'wc[1]' | sort | tr '\n' ' ')"
[ "$got" = "$want" ] || { echo "FAIL: got [$got] want [$want]" >&2; exit 1; }
echo "OK: pack_maps keeps real names and drops hostile ones"
