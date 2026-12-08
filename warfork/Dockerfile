# syntax=docker/dockerfile:1
#
# Racesow WARFORK 2.15.1 race server.
#
# Pinned to v2.15.1 (APP_PROTOCOL_VERSION 26) — this MATCHES the Warfork Steam
# clients players actually run. Building from 2.16 (proto 27) broke the map
# download handshake ("Unknown server command: initdownload" → "Download request
# timed out" → "Couldn't load maps/<x>.bsp"): the client/server download command
# set differs across that version gap.
#
# Builds warfork-qfusion @ v2.15.1 from source (ubuntu:20.04 + clang, no Steam:
# BUILD_STEAMLIB=0; 2.15.1 vendors its deps in-tree so there are NO submodules),
# lifts Gelmo's racesow projectile natives + applies our RS_Api*/RS_Mirror*/
# wrghost patches (all anchors verified on 2.15.1), paks the base assets (2.15.1
# has no `deploy` target), and runs OUR racemod as the `racesow` fs_game. All
# patch anchors + the AS2024 script-patch (2.15.1's AngelScript is method-style,
# same as 2.16) apply unchanged.
#
# Build from the REPO ROOT:
#   docker build -f warfork/Dockerfile -t warfork-race:racesow .

# ===========================================================================
# Stage 1: build wf_server + the racesow game module from 2.15.1 source.
# ===========================================================================
FROM ubuntu:20.04@sha256:8feb4d8ca5354def3d8fce243717141ce31e2c428701f6682bd2fafe15388214 AS builder
ARG DEBIAN_FRONTEND=noninteractive
# 2.15.1's own Dockerfile recipe: clang + these -dev libs; + python3 for patches.
RUN apt-get update && apt-get install -y --no-install-recommends \
        curl clang cmake build-essential ca-certificates git zip unzip python3 \
        libsdl2-dev libopenal-dev libvorbis-dev libtheora-dev \
        libfreetype6-dev libcurl4-gnutls-dev libssl-dev \
    && rm -rf /var/lib/apt/lists/*

ARG WARFORK_REPO=https://github.com/TeamForbiddenLLC/warfork-qfusion.git
# WARFORK_REF is the human-readable release; the build trusts only the COMMIT (a tag
# can be moved). v2.15.1 = 6228c72e... To update: review the diff, change both.
ARG WARFORK_REF=v2.15.1
ARG WARFORK_COMMIT=6228c72e809e2a1f8a83beaac4d3a26e04db94c3
WORKDIR /src
RUN git init -q . \
    && git remote add origin "${WARFORK_REPO}" \
    && git fetch -q --depth 1 origin "${WARFORK_COMMIT}" \
    && git checkout -q FETCH_HEAD \
    && [ "$(git rev-parse HEAD)" = "${WARFORK_COMMIT}" ]

# --- (1) racesow base projectile/prejump natives (vendored from Gelmo) --------
COPY warfork/enginepatches/g_racesow.cpp  source/game/g_racesow.cpp
COPY warfork/enginepatches/g_racesow.h    source/game/g_racesow.h
COPY warfork/enginepatches/gs_racesow.c   source/gameshared/gs_racesow.c
COPY warfork/enginepatches/gs_racesow.h   source/gameshared/gs_racesow.h
COPY warfork/enginepatches/patch-pjstate-natives.py /tmp/patch-pjstate-natives.py
# The pmove counters that FEED RS_QueryPjState. Without them the natives bind
# but always answer false, so the prejump rule (1 jump / 1 dash / 1 walljump
# before the start line) is silently unenforced. Warsow's module is built from
# DenMSC/racemod_2.1, which already carries these hooks; vanilla Warfork does
# not. Anchors verified byte-identical on 2.15.1.
COPY warfork/enginepatches/patch-pjcount-hooks.py /tmp/patch-pjcount-hooks.py
RUN cd source && python3 /tmp/patch-pjstate-natives.py \
    && python3 /tmp/patch-pjcount-hooks.py \
    && grep -q 'asFunc_RS_ResetPjState' game/g_ascript.cpp \
    && grep -q 'G_RemoveProjectiles( Entity @ )' game/g_ascript.cpp \
    && [ "$(grep -c 'racesow - pjcount' gameshared/gs_pmove.c)" = 4 ] \
    && grep -q 'clear prejump counters' gameshared/gs_pmove.c

# --- (2) our RS_Api* reporting + RS_Mirror* mesh + WR-ghost cull natives -------
COPY server/enginepatches/g_rs_api.cpp        source/game/g_rs_api.cpp
COPY server/enginepatches/g_rs_mirror.cpp     source/game/g_rs_mirror.cpp
COPY server/enginepatches/g_rs_mirrorbots.cpp source/game/g_rs_mirrorbots.cpp
COPY server/enginepatches/patch-api-natives.py    /tmp/patch-api-natives.py
COPY server/enginepatches/patch-mirror-natives.py /tmp/patch-mirror-natives.py
COPY server/enginepatches/patch-wrghost-cull.py   /tmp/patch-wrghost-cull.py
# Hide the cross-server mirror-bot ghosts (SVF_FAKECLIENT slots) from the
# getstatus/heartbeat player list, exactly as the Warsow image does — otherwise
# mesh ghosts leak out as real players on THIS server (inflated browser count,
# same player shown on two servers). The patch's sv_oob.c anchors match Warfork
# 2.15.1 byte-for-byte, so the shared script applies unchanged.
COPY server/enginepatches/patch-status-hide-bots.py /tmp/patch-status-hide-bots.py
# Live MOTD: re-read sv_MOTDString per "svmotd" request so an /admin/motd edit
# (pushed to sv_MOTDString by hrace/motd.as via the RS_ApiFetchMotd native) shows
# to newly connecting players without a restart. Anchor (SV_MOTD_Get_f) matches
# Warfork 2.15.1's server/sv_motd.c, so the shared script applies unchanged.
COPY server/enginepatches/patch-motd-live.py /tmp/patch-motd-live.py
# Quiet the connect/disconnect console spam from infra fake-clients (WR ghost +
# mesh mirror bots). Same game/p_client.cpp anchors as Warsow 2.1.2 (verified
# byte-identical in Warfork 2.15.1), so the shared script applies unchanged.
COPY server/enginepatches/patch-quiet-fakeclient-connect.py /tmp/patch-quiet-fakeclient-connect.py
# A brush entity with no "model" key must not be fatal. Upstream G_Error's here,
# which reaches Com_Error(ERR_DROP) -> SV_ShutdownGame and wedges the server
# (EU 2026-08-06 and 2026-08-08/38h, US 2026-08-09/12h — dvr_el, mntslick07,
# aryshok_mew, all still installed). Warsow already carries this fix via
# racemod_2.1; this is the Warfork half. WARFORK-ONLY, so it lives in
# warfork/enginepatches rather than the shared server/ set.
COPY warfork/enginepatches/patch-brushmodel-nonfatal.py /tmp/patch-brushmodel-nonfatal.py
# Race triggers. Stock multi_trigger FREES a trigger_once / wait -1 trigger after
# its first touch, and that is how most race maps build their checkpoint and
# finish volumes -- so the first player through consumed each CP/finish for
# everyone (their own next run included) until the next map. Warsow carries the
# racemod_2.1 fix (keep it alive in race); this is the Warfork half, plus the
# same tree's target_speaker relay. WARFORK-ONLY, like the brushmodel fix.
COPY warfork/enginepatches/patch-race-triggers.py /tmp/patch-race-triggers.py
# The rest of racemod_2.1's race fixes, so Warfork plays like Warsow:
#  - race-entities: doors/buttons, items, target_push, script spawn precedence,
#    spawnpoints-in-solid / Q3 floating spawnpoints (defrag map compatibility).
#  - race-weapons: wires Gelmo's rs_* weapon cvars (RS_Init) into combat and
#    weapon code exactly as racemod does -- weapon-jump physics parity (D2).
#  - quad-fix: the SAME script the Warsow image runs; it applies on top of
#    race-weapons unchanged (rs_quad_fix, default off).
#  - race-votepower: GT_VotePower weighted callvotes + g_vote_punishtime.
COPY warfork/enginepatches/patch-race-entities.py  /tmp/patch-race-entities.py
COPY warfork/enginepatches/patch-race-weapons.py   /tmp/patch-race-weapons.py
COPY server/enginepatches/patch-quad-fix.py         /tmp/patch-quad-fix.py
COPY warfork/enginepatches/patch-race-votepower.py /tmp/patch-race-votepower.py
# demolist split. Warfork's demolist/demoget already read the demos/server root
# (it never took racemod_2.1's per-map repoint), so here the patch only ADDS
# racedemolist/racedemoget for the per-map race demos — keeping one meaning for
# each command across all four nodes. The shared script detects which of the two
# source shapes it is looking at and applies the matching anchors.
COPY server/enginepatches/patch-demolist-split.py /tmp/patch-demolist-split.py
# Per-client RACE demos. Warfork's sv_demos.c only knows SERVER demos, so a
# player's personal-best run was never recorded and the three Client demo
# natives the gametype calls did not exist (the scripts had to be stubbed). The
# subsystem is vendored as its own translation unit next to sv_demos.c — the
# server/ CMakeLists globs "*.c", so no build-file change is needed — and the
# two patches below wire up its call sites and its AngelScript bindings.
COPY warfork/enginepatches/sv_racedemos.c source/server/sv_racedemos.c
COPY warfork/enginepatches/patch-racedemo-subsystem.py /tmp/patch-racedemo-subsystem.py
COPY warfork/enginepatches/patch-racedemo-natives.py   /tmp/patch-racedemo-natives.py
# Runtime map-pack rescans: sv_mapscan <seconds> plus a `mapscan` command, so a
# pack added to the map pool becomes votable without restarting the server. The
# SAME script the Warsow image runs: the only difference between the two trees
# is sv_defaultmap's default ("wdm1" vs "wfdm1"), which it detects.
COPY server/enginepatches/patch-mapscan.py /tmp/patch-mapscan.py
RUN cd source \
    && python3 /tmp/patch-api-natives.py \
    && python3 /tmp/patch-mirror-natives.py \
    && python3 /tmp/patch-wrghost-cull.py \
    && python3 /tmp/patch-status-hide-bots.py \
    && python3 /tmp/patch-motd-live.py \
    && python3 /tmp/patch-quiet-fakeclient-connect.py \
    && python3 /tmp/patch-brushmodel-nonfatal.py \
    && python3 /tmp/patch-race-triggers.py \
    && grep -q 'ent->wait <= 0 && !GS_RaceGametype()' game/g_trigger.cpp \
    && python3 /tmp/patch-race-entities.py \
    && python3 /tmp/patch-race-weapons.py \
    && python3 /tmp/patch-quad-fix.py \
    && python3 /tmp/patch-race-votepower.py \
    && grep -q 'SP_target_push' game/g_spawn.cpp \
    && grep -q 'RS_Init(); // racesow' game/g_spawn.cpp \
    && grep -q 'RS_SplashFrac4D( ENTNUM( ent )' game/g_combat.cpp \
    && grep -q 'rs_quad_fix->integer' game/g_combat.cpp \
    && grep -q 'rs_rocket_speed->integer' game/g_weapon.cpp \
    && grep -q 'GT_asCallVotePower' game/g_callvotes.cpp \
    && python3 /tmp/patch-demolist-split.py \
    && grep -q 'racesow-docker: demolist split' server/sv_demos.c \
    && grep -q 'racedemolist' server/sv_client.c \
    && python3 /tmp/patch-racedemo-subsystem.py \
    && python3 /tmp/patch-racedemo-natives.py \
    && grep -q 'race_demos'        server/server.h \
    && grep -q 'SV_RaceDemo_WriteSnap' server/sv_main.c \
    && grep -q 'racerecordpurge'   server/sv_ccmds.c \
    && grep -q 'objectGameClient_DemoStart' game/g_ascript.cpp \
    && grep -q 'entity disabled'          game/g_clip.cpp \
    && ! grep -q 'G_Error( "GClip_SetBrushModel' game/g_clip.cpp \
    && grep -q 'asFunc_RS_ApiReportRace'  game/g_ascript.cpp \
    && grep -q 'asFunc_RS_MirrorRefresh'  game/g_ascript.cpp \
    && grep -q 'asFunc_RS_ApiFetchRanks'  game/g_ascript.cpp \
    && grep -q 'asFunc_RS_ApiFetchAnnounce' game/g_ascript.cpp \
    && grep -q 'asFunc_RS_ApiFetchPlayerRecord' game/g_ascript.cpp \
    && grep -q 'asFunc_RS_ApiFetchMapTop' game/g_ascript.cpp \
    && grep -q 'asFunc_RS_ApiFetchSavedStart' game/g_ascript.cpp \
    && grep -q 'asFunc_RS_ApiSaveStart' game/g_ascript.cpp \
    && grep -q 'asFunc_RS_ApiFetchAwards' game/g_ascript.cpp \
    && grep -q 'asFunc_RS_ApiFetchTourney' game/g_ascript.cpp \
    && grep -q 'asFunc_RS_ApiTourneyJoin' game/g_ascript.cpp \
    && grep -q 'asFunc_RS_ApiReportRandomRun' game/g_ascript.cpp \
    && grep -q 'RS_MirrorLocalChat'       game/g_cmds.cpp \
    && grep -q 'rs_isWrGhost'             game/g_public.h \
    && grep -q 'rs_isWrGhost'             qcommon/snap_write.c \
    && grep -q 'racesow-docker: mirror-bot ghosts' server/sv_oob.c \
    && grep -q 'racesow-docker: live MOTD' server/sv_motd.c \
    && grep -q 'racesow-docker: fake clients' game/p_client.cpp \
    && python3 /tmp/patch-mapscan.py \
    && grep -q 'SV_MapScan_Frame(); // racesow-docker' server/sv_main.c \
    && grep -q 'sv_mapscan = Cvar_Get' server/sv_main.c

# --- build wf_server + game module (2.15.1: plain cmake, no preset/submodules) -
RUN export CC=clang CXX=clang++ \
    && cmake -S source -B build -DCMAKE_BUILD_TYPE=RelWithDebInfo -DBUILD_STEAMLIB=0 \
    && cmake --build build --target wf_server -j"$(nproc)" \
    && cmake --build build --target game      -j"$(nproc)" \
    # Assert our natives compiled into the module (log-string literals unique to
    # our impls — guards the silent-ship-unpatched-binary failure mode).
    && SO=source/build/basewf/libgame_x86_64.so \
    && strings "$SO" | grep -q 'RS_ApiReportRace' \
    && strings "$SO" | grep -q 'RS_ApiFetchPlayerRecord' \
    && strings "$SO" | grep -q 'RS_ApiFetchAnnounce' \
    && strings "$SO" | grep -q 'RS_ApiFetchSavedStart' \
    && strings "$SO" | grep -q 'RS_ApiSaveStart' \
    && strings "$SO" | grep -q 'RS_ApiFetchTourney' \
    && strings "$SO" | grep -q 'RS_ApiTourneyJoin' \
    && strings "$SO" | grep -q 'rs_api: spooled undeliverable report' \
    && strings "$SO" | grep -q 'rs_mirror: configured' \
    && strings "$SO" | grep -q 'RS_SetHideWrGhost' \
    && strings "$SO" | grep -q 'RS_QueryPjState' \
    # racesow weapon physics are live: RS_Init registers the rs_* cvars.
    && strings "$SO" | grep -q 'rs_rocket_maxKnockback' \
    && strings "$SO" | grep -q 'rs_quad_knockback_scale' \
    && strings "$SO" | grep -q 'GT_VotePower' \
    # The prejump counters must be CALLED, not merely present: `strings` would
    # pass on a build where patch-pjcount-hooks.py silently no-op'd, and the
    # symptom (prejump unenforced) is invisible until a player exploits it.
    # Call-site COUNT is not asserted — clang tail-merges PM_Jump's two
    # increments into one call — only that each is reached at least once.
    # Runtime map rescans are in the SERVER binary (patch-mapscan.py), not the
    # game module, so it needs its own assertion.
    && strings source/build/wf_server.x86_64 | grep -qx 'sv_mapscan' \
    && strings source/build/wf_server.x86_64 | grep -q 'mapscan: +%d map(s), %d on the list' \
    && objdump -d "$SO" > /tmp/libgame.dis \
    && grep -q 'call.*<RS_IncrementJumps>'     /tmp/libgame.dis \
    && grep -q 'call.*<RS_IncrementDashes>'    /tmp/libgame.dis \
    && grep -q 'call.*<RS_IncrementWallJumps>' /tmp/libgame.dis \
    && rm -f /tmp/libgame.dis \
    && strings "$SO" | grep -q 'RS_MIRROR_SIGN_KEY' \
    && objdump -p "$SO" | grep -qi 'NEEDED.*libcrypto' \
    && objdump -p "$SO" | grep -qi 'NEEDED.*curl'

# --- pak the base assets into basewf (no `deploy` target in 2.15.1) -----------
# assets/data*_21* are loose trees (scripts/maps/configs); zip each into a
# basewf pak the engine loads. Deterministic (-X, sorted) for stable checksums.
RUN cd assets \
    && for d in data*; do [ -d "$d" ] && ( cd "$d" && find . -type f | sort | zip -qX -@ "/src/source/build/basewf/$d.pk3" ); done \
    && ls -la /src/source/build/basewf/*.pk3

# ===========================================================================
# Stage 2: runtime (ubuntu:20.04, matching the 2.15.1 build toolchain libs).
# ===========================================================================
FROM ubuntu:20.04@sha256:8feb4d8ca5354def3d8fce243717141ce31e2c428701f6682bd2fafe15388214
ARG DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates curl zip unzip python3 coreutils \
        libsdl2-2.0-0 libopenal1 libvorbisfile3 libtheora0 libfreetype6 \
        libcurl3-gnutls libssl1.1 zlib1g \
    && rm -rf /var/lib/apt/lists/*

ENV WF_DIR=/warfork \
    FS_GAME=racesow

# Built engine + packaged basewf (racesow-native libgame + base data paks).
COPY --from=builder /src/source/build ${WF_DIR}

# --- package our racemod as the `racesow` fs_game (with AS2024 script-patch) --
COPY server/racemod/source/progs /tmp/racesow/progs
COPY warfork/scriptpatches/patch-scripts-as2024.py /tmp/patch-scripts-as2024.py
RUN set -eux; \
    python3 /tmp/patch-scripts-as2024.py /tmp/racesow/progs; \
    mkdir -p "${WF_DIR}/${FS_GAME}"; \
    cd /tmp/racesow; \
    zip -rqX "${WF_DIR}/${FS_GAME}/hrace.pk3" . -x '.*'; \
    rm -rf /tmp/racesow; \
    unzip -p "${WF_DIR}/${FS_GAME}/hrace.pk3" progs/gametypes/hrace.gt >/dev/null

# --- client UI/HUD pak (racehud v8 + the "Race options" menu) -----------------
# hrace.as GT_InitGametype pure-indexes racemod_ui_v8.txt, so with sv_pure the
# connecting client is told to download this pak automatically (it is the same
# ui/porkui/ RmlUi system Warfork's basewf uses). Deterministic pak (fixed
# mtimes, sorted, UTC) so every server references the same checksum. The name
# deliberately does NOT end in "pure" — clients refuse explicit-pure paks from
# anywhere but the (dead) official mirror. Same clientdata as the Warsow image.
COPY server/clientdata /tmp/clientdata
RUN set -eux; \
    cd /tmp/clientdata; \
    find ui huds gfx scripts sounds racemod_ui_v8.txt -exec touch -t 200901010000.00 {} +; \
    find ui huds gfx scripts sounds racemod_ui_v8.txt -type f ! -name '.*' | sort \
        | TZ=UTC zip -X -D "${WF_DIR}/${FS_GAME}/racemod_ui_v8_local.pk3" -@; \
    unzip -p "${WF_DIR}/${FS_GAME}/hrace.pk3" progs/gametypes/hrace.as | grep -q 'racemod_ui_v8.txt'; \
    unzip -Z1 "${WF_DIR}/${FS_GAME}/racemod_ui_v8_local.pk3" | grep -qx 'racemod_ui_v8.txt'; \
    rm -rf /tmp/clientdata

# --- server config + shared map cycle + entrypoint ---------------------------
COPY warfork/configs/server.cfg "${WF_DIR}/${FS_GAME}/configs/server/server.cfg"
COPY server/configs/mappool.txt "${WF_DIR}/${FS_GAME}/mappool.txt"
COPY warfork/entrypoint.sh /entrypoint.sh
# Bad-map crash recovery. Shared verbatim with the Warsow image (it is POSIX sh
# and reads only MAPLIST/INSTALLED/INGEST_*), so both games get the same
# quarantine semantics from one file. Must sit beside /entrypoint.sh.
COPY server/crashguard.sh  /crashguard.sh
# Cached installed-map scan, shared verbatim with the Warsow image. Sourced by
# the entrypoint from its own directory, so it must sit beside /entrypoint.sh.
# Without it the boot reads every one of ~4,600 packs, which against the NFS
# map store takes over twenty minutes with the server unreachable.
COPY server/mapscan-lib.sh /mapscan-lib.sh
# Same watchdog as the Warsow image — one script, both games (it reads SV_PORT).
COPY server/gamehealth.sh /usr/local/bin/gamehealth.sh
RUN chmod +x /entrypoint.sh /crashguard.sh /usr/local/bin/gamehealth.sh

RUN useradd -r -m -d /home/warfork warfork \
    && mkdir -p "${WF_DIR}/${FS_GAME}/demos" "${WF_DIR}/${FS_GAME}/topscores" "${WF_DIR}/${FS_GAME}/racelog" \
    && chown -R warfork:warfork "${WF_DIR}"
USER warfork
WORKDIR ${WF_DIR}

# game UDP, http/pak TCP, cross-server mesh UDP
EXPOSE 44410/udp 44411/tcp 44451/udp

ENTRYPOINT ["/entrypoint.sh"]
