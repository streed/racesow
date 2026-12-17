/*
Copyright (C) 2009-2010 Chasseur de bots

This program is free software; you can redistribute it and/or
modify it under the terms of the GNU General Public License
as published by the Free Software Foundation; either version 2
of the License, or (at your option) any later version.

This program is distributed in the hope that it will be useful,
but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.

See the GNU General Public License for more details.

You should have received a copy of the GNU General Public License
along with this program; if not, write to the Free Software
Foundation, Inc., 59 Temple Place - Suite 330, Boston, MA  02111-1307, USA.
*/

enum Verbosity {
    Verbosity_Silent,
    Verbosity_Verbose,
};

uint numCheckpoints = 0;
bool demoRecording = false;

// Player hitbox, used to un-stick spawn points embedded in geometry (see the
// info_player_deathmatch handling in GT_SpawnGametype).
Vec3 playerMins( -16.0, -16.0, -24.0 );
Vec3 playerMaxs(  16.0,  16.0,  40.0 );
const float HITBOX_EPSILON = 0.01f;

// Entity finder: indexes notable map entities at spawn for "/position find".
// (Definition in hrace/entityfinder.as; population in GT_SpawnGametype.)
EntityFinder entityFinder;
const uint SLICK_ABOVE = 32;
const uint SLICK_BELOW = 2048;

// ch : MM
const uint RECORD_SEND_INTERVAL = 5 * 60 * 1000; // 5 minutes
uint lastRecordSent = 0;

// msc: practicemode message
uint practiceModeMsg, defaultMsg;

const String SERVER_NAME = S_COLOR_YELLOW + "livesow.net";

const uint UINT_MAX = 4294967295;

// TV auto-director: a dedicated spectator whose clean name equals rs_tv_name is
// driven ENTIRELY server-side (see RACE_TvDirectorThink) so the website video
// stream follows the action with no client-side input. Empty = disabled (normal
// servers unaffected); the game box sets it via EXTRA_ARGS / server env.
Cvar rs_tv_name( "rs_tv_name", "", 0 );
// The clean name of whoever the director is currently showing, published into
// serverinfo (CVAR_SERVERINFO) so the capture encoder can read it via getstatus
// and the website can caption "watching <player>". Empty = free-fly / idle.
// (Kept < MAX_INFO_VALUE and sanitized via RACE_CleanForServerInfo before setting.)
Cvar rs_tv_pov( "rs_tv_pov", "", CVAR_SERVERINFO );
// Auto-join genuine humans to the players team on connect. A dedicated race
// server is meant to drop you straight into the run: the Warsow client
// auto-joins an isRace gametype, but the retail Warfork client does not (join is
// UI-driven), so real players sit in TEAM_SPECTATOR where preRace() is false and
// startRace() silently no-ops (no start line trip, hence no finish either). On
// Warsow the client has already joined by the time enterGame fires, so the
// TEAM_SPECTATOR guard below makes this inert there. Set 0 to require a manual
// join.
Cvar rs_autojoin( "rs_autojoin", "1", 0 );
// Cleaned form of rs_tv_name, memoised against the raw cvar value it was
// derived from. RACE_IsTvClient is asked per client per FRAME — the TV
// auto-director loop and RACE_AnyHumanPresent both walk every slot every frame,
// and the mirror publish walks them again at 10Hz — and it used to rebuild the
// wanted name from the cvar on every one of those calls: two throwaway Strings
// for a value that changes when an admin edits a cvar, i.e. essentially never.
// The raw string is the cache key rather than a "dirty" flag so a live
// "set rs_tv_name ..." still takes effect on the very next call.
String raceTvNameRaw = "";
String raceTvNameClean = "";
bool RACE_IsTvClient( Client@ client )
{
    if ( @client is null )
        return false;
    String raw = rs_tv_name.string;
    if ( raw.length() == 0 )
        return false; // no camera configured: nothing can be it
    if ( raw != raceTvNameRaw )
    {
        raceTvNameRaw = raw;
        raceTvNameClean = raw.removeColorTokens().tolower();
    }
    if ( raceTvNameClean.length() == 0 )
        return false; // a name of nothing but colour tokens matches nobody
    return client.name.removeColorTokens().tolower() == raceTvNameClean;
}

// the player has finished the race. This entity times his automatic respawning
void race_respawner_think( Entity@ respawner )
{
    Client@ client = G_GetClient( respawner.count );

    // for accuracy, reset scores.
    target_score_init( client );

    // the client may have respawned on their own, so check if they are in postRace
    if ( RACE_GetPlayer( client ).postRace && client.team != TEAM_SPECTATOR )
        client.respawn( false );

    respawner.freeEntity(); // free the respawner
}

///*****************************************************************
/// LOCAL FUNCTIONS
///*****************************************************************

Client@[] RACE_GetSpectators( Client@ client )
{
    Client@[] speclist;
    for ( int i = 0; i < maxClients; i++ )
    {
        Client@ specClient = @G_GetClient(i);

        if ( specClient.chaseActive && specClient.chaseTarget == client.getEnt().entNum )
            speclist.push_back( @specClient );
    }
    return speclist;
}

// a player has just died. The script is warned about it so it can account scores
void RACE_playerKilled( Entity@ target, Entity@ attacker, Entity@ inflicter )
{
    if ( @target == null || @target.client == null )
        return;

    // for accuracy, reset scores.
    target_score_init( target.client );

    RACE_GetPlayer( target.client ).cancelRace();
}

void RACE_SetUpMatch()
{
    int i, j;
    Entity@ ent;
    Team@ team;

    gametype.shootingDisabled = false;
    gametype.readyAnnouncementEnabled = false;
    gametype.scoreAnnouncementEnabled = false;
    gametype.countdownEnabled = true;

    gametype.pickableItemsMask = gametype.spawnableItemsMask;
    gametype.dropableItemsMask = gametype.spawnableItemsMask;

    // clear player stats and scores, team scores

    for ( i = TEAM_PLAYERS; i < GS_MAX_TEAMS; i++ )
    {
        @team = G_GetTeam( i );
        team.stats.clear();
    }

    G_RemoveDeadBodies();

    // ch : clear last recordSentTime
    lastRecordSent = levelTime;
}

uint[] rules_timestamp( maxClients );
void RACE_ShowRules(Client@ client, int delay)
{
    if ( delay > 0 )
    {
        rules_timestamp[client.playerNum] = levelTime + delay;
        return;
    }
    rules_timestamp[client.playerNum] = 0;

    //client.printMessage( S_COLOR_WHITE + "Due to recent events, this server will enforce the following rules:\n" );
    //client.printMessage( S_COLOR_WHITE + "\n" );
    client.printMessage( S_COLOR_WHITE + "\u2022 Be respectful towards other players\n" );
    client.printMessage( S_COLOR_WHITE + "\u2022 No bigotry or hate speech\n" );
    client.printMessage( S_COLOR_WHITE + "\u2022 No threats or provocative behaviour towards players or admins\n" );
    client.printMessage( S_COLOR_WHITE + "\u2022 No attempts to cause lag on the server by any means\n" );
    client.printMessage( S_COLOR_WHITE + "\u2022 No forced attacks against livesow or warsow affiliated services\n" );
    client.printMessage( S_COLOR_WHITE + "\u2022 No spreading of harmful software\n" );
    client.printMessage( S_COLOR_WHITE + "\u2022 No promoting of illegal activities\n" );
    client.printMessage( S_COLOR_WHITE + "\u2022 No evading of bans or mutes\n" );
    client.printMessage( S_COLOR_WHITE + "\u2022 All hail our duck overlords\n" );
    client.printMessage( S_COLOR_WHITE + "\n" );
    client.printMessage( S_COLOR_WHITE + "Breaking any of these rules can result in a ban.\n" );
    client.printMessage( S_COLOR_WHITE + "If you are banned or have any objection towards these rules,\n" );
    client.printMessage( S_COLOR_WHITE + "feel free to contact an admin on #livesow @ irc.quakenet.org\n" );

    G_Print("Showing rules to: "+client.name+"\n");
}

void RACE_ShowIntro(Client@ client)
{
    // Never pop the intro menu onto the TV director's video stream.
    if ( RACE_IsTvClient( client ) )
        return;
    if ( client.getUserInfoKey("racemod_seenintro").toInt() == 0 )
    {
        client.execGameCommand("meop racemod_main");
    }
}

///*****************************************************************
/// MODULE SCRIPT CALLS
///*****************************************************************

bool GT_Command( Client@ client, const String &cmdString, const String &argsString, int argc )
{
    if ( cmdString == "gametypemenu" )
        return Cmd_GametypeMenu( client, cmdString, argsString, argc );
    else if ( cmdString == "gametype" )
        return Cmd_Gametype( client, cmdString, argsString, argc );
    else if ( cmdString == "cvarinfo" )
        return Cmd_CvarInfo( client, cmdString, argsString, argc );
    else if ( cmdString == "callvotevalidate" )
        return Cmd_CallvoteValidate( client, cmdString, argsString, argc );
    else if ( cmdString == "callvotepassed" )
        return Cmd_CallvotePassed( client, cmdString, argsString, argc );
    else if ( cmdString == "m" )
        return Cmd_PrivateMessage( client, cmdString, argsString, argc );
    else if ( cmdString == "racerestart" || cmdString == "kill" || cmdString == "join" )
        return Cmd_RaceRestart( client, cmdString, argsString, argc );
    else if ( cmdString == "practicemode" )
        return Cmd_Practicemode( client, cmdString, argsString, argc );
    else if ( cmdString == "seed" || cmdString == "newseed" )
        return RACE_MetaCommand( client, cmdString, argsString, argc );
    else if ( cmdString == "noclip" )
        return Cmd_Noclip( client, cmdString, argsString, argc );
    else if ( cmdString == "reverse" )
        return Cmd_Reverse( client, cmdString, argsString, argc );
    else if ( cmdString == "showtriggers" )
        return Cmd_ShowTriggers( client, cmdString, argsString, argc );
    else if ( cmdString == "showslick" )
        return Cmd_ShowSlick( client, cmdString, argsString, argc );
    else if ( cmdString == "position" )
        return Cmd_Position( client, cmdString, argsString, argc );
    else if ( cmdString == "top" )
        return Cmd_Top( client, cmdString, argsString, argc );
    else if ( cmdString == "mark" )
        return Cmd_Mark( client, cmdString, argsString, argc );
    else if ( cmdString == "prerandmap" )
        return Cmd_PreRandmap( client, cmdString, argsString, argc );
    else if ( cmdString == "lastrecs" )
        return Cmd_LastRecs( client, cmdString, argsString, argc );
    else if ( cmdString == "cps" )
        return Cmd_CPs( client, cmdString, argsString, argc );
    else if ( cmdString == "maplist" )
        return Cmd_Maplist( client, cmdString, argsString, argc );
    else if ( cmdString == "help" )
        return Cmd_Help( client, cmdString, argsString, argc );
    else if ( cmdString == "rules")
        return Cmd_Rules( client, cmdString, argsString, argc );
    else if ( cmdString == "who" )
        return Cmd_MirrorWho( client, cmdString, argsString, argc );
    else if ( cmdString == "watch" )
        return Cmd_MirrorWatch( client, cmdString, argsString, argc );
    else if ( cmdString == "meshvote" || cmdString == "mv" )
        return Cmd_MeshVote( client, cmdString, argsString, argc );
    else if ( cmdString == "flag" )
        return Cmd_Flag( client, cmdString, argsString, argc );
    else if ( cmdString == "lastmaps" )
        return Cmd_LastMaps( client, cmdString, argsString, argc );
    else if ( cmdString == "savestart" )
        return Cmd_SaveStart( client, cmdString, argsString, argc );
    else if ( cmdString == "clearstart" )
        return Cmd_ClearStart( client, cmdString, argsString, argc );
    else if ( cmdString == "copystart" )
        return Cmd_CopyStart( client, cmdString, argsString, argc );
    else if ( cmdString == "servers" || cmdString == "hop" )
        return Cmd_Servers( client, cmdString, argsString, argc );
    else if ( cmdString == "tournament" || cmdString == "tourney" )
        return Cmd_Tournament( client, cmdString, argsString, argc );
    else if ( cmdString == "tmaps" )
        return Cmd_TourneyMaps( client, cmdString, argsString, argc );
    else if ( cmdString == "tourneyvote" || cmdString == "tvote" )
        return Cmd_TourneyVote( client, cmdString, argsString, argc );
    else if ( cmdString == "duel" )
        return Cmd_Duel( client, cmdString, argsString, argc );
    else if ( cmdString == "accept" )
        return Cmd_DuelAccept( client, cmdString, argsString, argc );
    else if ( cmdString == "decline" )
        return Cmd_DuelDecline( client, cmdString, argsString, argc );
    else if ( cmdString == "forfeit" )
        return Cmd_DuelForfeit( client, cmdString, argsString, argc );

    // Answer the client who typed it, not the whole server: G_PrintMsg with a
    // null entity BROADCASTS, so an unrecognised command printed its name to
    // everyone connected. Only a gametype-registered command reaches GT_Command,
    // so this is a "we registered a command and forgot to dispatch it" notice —
    // it belongs to the one person seeing the dead command, and the server
    // console keeps the record for whoever has to add the missing branch.
    if ( @client != null )
        client.printMessage( S_COLOR_RED + "Unknown command: " + cmdString + "\n" );
    G_Print( "hrace: unhandled registered command '" + cmdString + "'\n" );

    return false;
}

// When this function is called the weights of items have been reset to their default values,
// this means, the weights *are set*, and what this function does is scaling them depending
// on the current bot status.
// Player, and non-item entities don't have any weight set. So they will be ignored by the bot
// unless a weight is assigned here.
bool GT_UpdateBotStatus( Entity@ self )
{
    return false; // let the default code handle it itself
}

// select a spawning point for a player
Entity@ GT_SelectSpawnPoint( Entity@ self )
{
    return GENERIC_SelectBestRandomSpawnPoint( self, "info_player_deathmatch" );
}

String@ GT_ScoreboardMessage( uint maxlen )
{
    String scoreboardMessage = "";
    String entry;
    Team@ team;
    Player@ player;
    Player@ best;
    int i;
    uint minTime;
    int minPos;
    //int readyIcon;

    @team = G_GetTeam( TEAM_PLAYERS );

    // &t = team tab, team tag, team score (doesn't apply), team ping (doesn't apply)
    entry = "&t " + int( TEAM_PLAYERS ) + " 0 " + team.ping + " ";
    if ( scoreboardMessage.length() + entry.length() < maxlen )
        scoreboardMessage += entry;

    minTime = 0;
    minPos = -1;

    do
    {
        @best = null;

        // find the next best time
        for ( i = 0; @team.ent( i ) != null; i++ )
        {
            @player = RACE_GetPlayer( team.ent( i ).client );

            if ( player.best_recordTime.isFinished() &&
                    ( player.best_recordTime.getFinishTime() > minTime || ( player.best_recordTime.getFinishTime() == minTime && player.pos >= minPos ) ) &&
                    ( @best == null || player.best_recordTime.getFinishTime() < best.best_recordTime.getFinishTime() || ( player.best_recordTime.getFinishTime() == best.best_recordTime.getFinishTime() && player.pos < best.pos ) ) )
                @best = player;
        }
        if ( @best != null )
        {
            entry = best.scoreboardEntry();
            if ( scoreboardMessage.length() + entry.length() < maxlen )
                scoreboardMessage += entry;
            minTime = best.best_recordTime.getFinishTime();
            minPos = best.pos + 1;
        }
    }
    while ( @best != null );

    // add players without time
    for ( i = 0; @team.ent( i ) != null; i++ )
    {
        // the WR ghost racer is a fake client with no time — hide it here
        if ( team.ent( i ).client.playerNum == raceGhostBotSlot )
            continue;

        @player = RACE_GetPlayer( team.ent( i ).client );

        if ( !player.best_recordTime.isFinished() )
        {
            entry = player.scoreboardEntry();
            if ( scoreboardMessage.length() + entry.length() < maxlen )
                scoreboardMessage += entry;
        }
    }

    return scoreboardMessage;
}

// Some game actions trigger score events. These are events not related to killing
// oponents, like capturing a flag
// Warning: client can be null
void GT_ScoreEvent( Client@ client, const String &score_event, const String &args )
{
    if ( score_event == "dmg" )
    {
    }
    else if ( score_event == "kill" )
    {
        Entity@ attacker = null;

        if ( @client != null )
            @attacker = client.getEnt();

        int arg1 = args.getToken( 0 ).toInt();
        int arg2 = args.getToken( 1 ).toInt();

        // target, attacker, inflictor
        RACE_playerKilled( G_GetEntity( arg1 ), attacker, G_GetEntity( arg2 ) );
    }
    else if ( score_event == "award" )
    {
    }
    else if ( score_event == "enterGame" )
    {
        if ( @client != null )
        {
            RACE_GetPlayer( client ).clear();
            RACE_UpdateHUDTopScores();

            // Drop genuine humans straight onto the players team so crossing the
            // start line trips the timer (see rs_autojoin above). Mirror bots
            // (they represent peer-server players) and the TV director stay
            // spectators. Reuses the exact team+respawn the `join` command runs
            // (commands.as, Cmd_RaceRestart).
            if ( rs_autojoin.integer != 0
                    && client.team == TEAM_SPECTATOR
                    && !RACE_IsPuppet( client )
                    && !RACE_IsTvClient( client ) )
            {
                client.team = TEAM_PLAYERS;
                client.respawn( false );
            }

            // Seed this player's own PB (rank + time + checkpoint splits) from
            // the central DB so their scoreboard Pos/time shows and the live
            // checkpoint comparison is ready even when they are ranked past the
            // local top-50 board (playerrecord.as; no-op when the feature is off).
            RACE_TriggerPlayerRecordFetch( RACE_GetPlayer( client ) );

            // Pull this player's saved START for this map so they spawn where
            // they left off (savedstarts.as; no-op when the feature is off).
            RACE_TriggerSavedStartFetch( RACE_GetPlayer( client ) );

            // Greet them with the wider-mesh picture (who's online elsewhere +
            // the commands that tie the servers together). No-op solo / off-mesh.
            RACE_MirrorGreet( client );
        }

        RACE_ShowRules(client, 2000);

        // ch : begin fetching records over interweb
        // MM_FetchRaceRecords( client.getEnt() );
    }
    else if ( score_event == "connect" )
    {
        // fired by p_client.cpp ClientConnect on GENUINE connects only (not the
        // soft reconnect every client does on a map change), so the mirror
        // "connected" notice is announced once per real join. netname is set
        // just before this event, so client.name is valid here.
        if ( @client != null )
            RACE_MirrorPlayerJoined( client );
    }
    else if ( score_event == "disconnect" )
    {
        // fired by p_client.cpp ClientDisconnect; announce the leave to the
        // mirror mesh so peers drop the ghost instantly instead of aging it out
        if ( @client != null )
        {
            // Close this client's spawn demo before the slot is reused. The demo
            // now starts at spawn, so a disconnect (which, unlike a map change,
            // is NOT followed by a respawn that would reset it) would otherwise
            // orphan an in-progress .rec. No-op if none / a fake client.
            if ( rsRecordDemos.boolean )
                client.demoCancel();
            RACE_MirrorPlayerLeft( client );
            // a dropped mirror bot (e.g. kicked) must stop being driven
            RACE_MirrorBotDisconnected( client );
            // report their uncounted race starts before the slot is reused
            RACE_FlushAttempts( client );
            // drop their mesh-vote ballot so the slot's next occupant doesn't inherit it
            RACE_MeshVoteClientLeft( client.playerNum );
            // free their /mark dummy now, while the handle is still valid —
            // otherwise the edict stays orphaned in the world until map change
            // (and SVF_ONLYOWNER would show it to the slot's next occupant)
            Player@ leaver = RACE_GetPlayer( client );
            if ( @leaver.marker != null )
            {
                leaver.marker.unlinkEntity();
                leaver.marker.freeEntity();
                @leaver.marker = null;
            }
            // Same reasoning for the /showtriggers wireframe: up to 300 beam
            // edicts per player that Player.clear() only frees when the NEXT
            // occupant enters — on a long map session leavers would strand
            // them against the engine's fixed edict budget.
            leaver.freeTriggerMarkers();
            leaver.showingTriggers = false;
            // Same for the /showslick outline (its own beam pool, up to
            // SLICK_MAX_BEAMS edicts per player).
            leaver.freeSlickMarkers();
            leaver.showingSlick = false;
            leaver.slickScanned = false;
        }
    }
    else if ( score_event == "userinfochanged" )
    {
        if ( @client != null )
        {
            // Pick up a live change to cg_raceShowWorldRecord (the per-client WR
            // ghost toggle) the moment the player flips it in Race Options.
            RACE_GhostApplyClientPref( client );

            Player@ player = RACE_GetPlayer( client );
            // Restore this player's record + rank from the board by CLEAN NAME.
            // (The old seed here matched by getMMLogin(), which is always empty
            // now that the Warsow auth servers are gone, so it never fired and a
            // returning player showed a blank scoreboard "Pos" / time until they
            // re-finished this session.) Then stamp the true global rank.
            player.seedBestFromBoard();
            // The nick may have just changed, so any rank stamped from a finish
            // under the OLD one no longer describes this player — drop it before
            // re-reading the board, or the hold would keep showing it.
            RACE_ClearFinishRankStamp( player );
            RACE_ApplyGlobalRankTo( player );
            // A rename changes which DB record is "theirs": re-fetch on the new
            // clean name so best_recordTime/Pos follow the current nick.
            RACE_TriggerPlayerRecordFetch( player );
            player.setName();
        }
    }
}

// a player is being respawned. This can happen from several ways, as dying, changing team,
// being moved to ghost state, be placed in respawn queue, being spawned from spawn queue, etc
void GT_PlayerRespawn( Entity@ ent, int old_team, int new_team )
{
    if ( pending_endmatch )
    {
        if ( ent.client.team != TEAM_SPECTATOR )
        {
          ent.client.team = TEAM_SPECTATOR;
          ent.client.respawn(false);
        }

        if ( !Pending_AnyRacing() )
        {
          pending_endmatch = false;
          pending_endmatch_since = 0;
          match.launchState(MATCH_STATE_POSTMATCH);
        }

        return;
    }

    // Mirror bots (fake clients representing remote players) are driven entirely
    // by the mesh layer — skip the normal race spawn setup so it doesn't fight
    // their frozen, streamed position/view.
    if ( RACE_IsPuppetNum( ent.client.playerNum ) )
        return;

    // Re-apply this player's cg_raceShowWorldRecord choice: a level reload zeroes
    // the per-client visibility flag the engine reads, so re-assert it each spawn.
    RACE_GhostApplyClientPref( ent.client );

    Player@ player = RACE_GetPlayer( ent.client );
    player.cancelRace();

    player.setQuickMenu();
    player.updateScore();
    if ( old_team != TEAM_PLAYERS && new_team == TEAM_PLAYERS )
    {
        // A spectator joining the race: restore their record + rank from the
        // board by clean name so their scoreboard "Pos"/time shows immediately,
        // without waiting for a finish this session.
        player.seedBestFromBoard();
        player.updatePos();
        RACE_ApplyGlobalRankTo( player );
        // Also pull this player's own PB (splits included) from the central DB
        // so an outside-top-50 racer gets their Pos/time + checkpoint comparison.
        RACE_TriggerPlayerRecordFetch( player );
        // ...and their saved START, so a returning player spawns where they left
        // off (applied from the think loop once they are a live prerace body).
        RACE_TriggerSavedStartFetch( player );
    }

    if ( ent.isGhosting() )
    {
        // Not spawning as an alive racer (spectating / dead / between rounds):
        // stop any running spawn demo so we never record a spectator POV.
        player.release = 0; // never carry a recall-hold freeze into a ghost body
        if ( rsRecordDemos.boolean )
            ent.client.demoCancel();
        return;
    }

    // Begin this life's per-client demo at SPAWN (not at the start line), so the
    // saved run includes the run-up from the spawn point. The demo runs
    // untouched through startRace()/cancelRace() and is kept (personal best) or
    // discarded by completeRace(); the next spawn replaces it. demoCancel first
    // clears any leftover recording from a previous life. The engine's race-demo
    // subsystem skips bots internally and no-ops when the cvar is off; mirror
    // bots already returned above.
    // ...except on the meta map, which records nothing: its runs are not
    // records (see metamap.as), so there is no personal best for a demo to be
    // kept against and nothing on the site would ever link one.
    if ( rsRecordDemos.boolean && !RACE_IsMetaMap() )
    {
        ent.client.demoCancel();
        ent.client.demoStart( RACE_DemoName( ent.client ) );
    }

    // set player movement to pass through other players
    ent.client.pmoveFeatures = ent.client.pmoveFeatures | PMFEAT_GHOSTMOVE;

    if ( gametype.isInstagib )
        ent.client.inventoryGiveItem( WEAP_INSTAGUN );
    else
        ent.client.inventorySetCount( WEAP_GUNBLADE, 1 );

    // select rocket launcher if available
    if ( ent.client.canSelectWeapon( WEAP_ROCKETLAUNCHER ) )
        ent.client.selectWeapon( WEAP_ROCKETLAUNCHER );
    else
        ent.client.selectWeapon( -1 ); // auto-select best weapon in the inventory

    G_RemoveProjectiles( ent );
    RS_ResetPjState( ent.client.playerNum );

    player.loadPosition( "", Verbosity_Silent );

    // ...and on the meta map, override it: the route is dealt fresh, so a
    // position saved against an older one points into empty air. Everyone
    // starts on the start pad (metamap.as). No-op on every other map.
    RACE_MetaPlayerSpawn( player );

    // noclip-spawn (from /noclip while dead or spectating): put the fresh body
    // into noclip and clear any recall-freeze so checkRelease can't yank it back
    // out. Runs BEFORE the recall-freeze block below (mirrors hettoo's spawn
    // ordering, where noclip-spawn and recall-freeze are mutually exclusive).
    if ( player.noclipSpawn )
    {
        if ( player.practicing )
        {
            ent.moveType = MOVETYPE_NOCLIP;
            ent.velocity = Vec3(0,0,0);
            player.noclipWeapon = ent.client.pendingWeapon;
        }
        player.recalled = false;
        player.release = 0;
        player.noclipSpawn = false;
    }

    // Reversed racers spawn at the reverse start: enableReverse()/finalizeReverse
    // stored that spot in the prerace slot, so the loadPosition("") above already
    // placed them there. Clear the fine-tune flag so a death mid-setup respawns
    // armed at the saved spot (enableReverse sets reverseSetup AFTER its own
    // join-respawn, so this can't clobber a fresh setup).
    if ( player.reversed )
    {
        player.reverseSetup = false;
        // Re-derive start-on-exit from the spawn just loaded: if it sits inside a
        // finish volume, the timer waits for the player to LEAVE (checkReverseStart)
        // instead of firing on the touch already active at the spawn. (During
        // enableReverse's own join-respawn this runs before the reverse spawn is
        // stored, but reverseSetup is set true right after, so it's harmless.)
        player.reverseAwaitFinishExit = player.insideFinishVolume();
    }

    // Recall delay: freeze a recalled respawn for recallHold frames so
    // walljump/dash starts are timing-consistent (checkRelease unfreezes).
    if ( player.recalled )
    {
        ent.moveType = MOVETYPE_NONE;
        // capture the weapon the loaded position gave us, so any manual
        // unfreeze path (selectWeapon(noclipWeapon)) restores it — the field
        // is otherwise zero (WEAP_NONE) for players who never noclipped
        player.noclipWeapon = ent.client.pendingWeapon;
        player.release = player.recallHold;
    }

    // msc: permanent practicemode message
    Client@ ref = ent.client;
    if ( ref.team == TEAM_SPECTATOR && ref.chaseActive && ref.chaseTarget != 0 )
        @ref = G_GetEntity( ref.chaseTarget ).client;
    if ( RACE_GetPlayer( ref ).practicing && ref.team != TEAM_SPECTATOR )
        ent.client.setHelpMessage( practiceModeMsg );
    else
        ent.client.setHelpMessage( defaultMsg );
}

// Thinking function. Called each frame
void GT_ThinkRules()
{
    if ( match.scoreLimitHit() || match.timeLimitHit() || match.suddenDeathFinished() )
        match.launchState( match.getState() + 1 );

    // before the postmatch early-return, so cross-server chat/ghosts keep
    // flowing while the scoreboard is up
    RACE_MirrorThink();

    // Overtime (a map vote passed while someone is racing) ends at the cap:
    // same exit as when the last racer finishes (see GT_PlayerRespawn). The
    // runs still going are cancelled first: launchState asks
    // GT_MatchStateFinished again, and Pending_AnyRacing would otherwise just
    // re-open the overtime.
    if ( pending_endmatch && levelTime - pending_endmatch_since >= OVERTIME_MAX_MS )
    {
        G_PrintMsg( null, S_COLOR_ORANGE + "Overtime limit reached - ending the match.\n" );
        for ( int i = 0; i < maxClients; i++ )
        {
            Client@ c = G_GetClient( i );
            if ( c.state() < CS_SPAWNED || RACE_IsPuppetNum( i ) )
                continue;
            Player@ p = RACE_GetPlayer( c );
            if ( p.inRace )
                p.cancelRace();
        }
        pending_endmatch = false;
        pending_endmatch_since = 0;
        match.launchState( MATCH_STATE_POSTMATCH );
    }

    // The meta map's dealer: keeps the route built a few pieces ahead of
    // whoever is furthest along. No-op on every other map (metamap.as).
    RACE_MetaThink();

    // live top scores from the central API (no-op when rs_api_top_url is
    // empty); also before the early-return so records stay current postmatch
    RACE_ApiTopThink();

    // replies to "/top <map>" (no-op when rs_api_top_url is empty, and when
    // nobody is waiting): the central DB is the source of truth for records, so
    // the command asks it and this prints the board when it lands (apitop.as)
    RACE_ApiMapTopThink();

    // live map blocklist from the central admin (no-op when rs_api_blocked_url
    // is empty); keeps the vote pool current so a map blocked in the web admin
    // drops out of randmap/meshvote/prerandmap without a server restart
    RACE_ApiBlockedThink();

    // per-map weapon table from the central DB (no-op when rs_api_mapweapons_url
    // is empty); lets `callvote randmap rl` / `randmap strafe` filter the vote
    // pool by what a map plays like (mapweapons.as)
    RACE_ApiMapWeaponsThink();

    // recently-played maps from the central DB (no-op when rs_api_lastmaps_url
    // is empty); caches the last-played list so the in-game /lastmaps command
    // answers instantly (lastmaps.as)
    RACE_ApiLastMapsThink();

    // live MOTD from the central admin (no-op when rs_api_motd_url is empty);
    // an edit at /admin/motd shows to newly connecting players without a
    // restart (feeds sv_MOTDString, which the patched engine re-reads per
    // connect)
    RACE_ApiMotdThink();

    // live per-map global ranks from the central DB (no-op when rs_api_ranks_url
    // is empty); gives every connected player a true scoreboard "Pos" — even
    // those ranked past the local top-50 board
    RACE_ApiRanksThink();

    // per-player PB fetched on join (no-op when rs_api_player_record_url is
    // empty): applies each joiner's own record — rank, time and checkpoint
    // splits — so an outside-top-50 racer's scoreboard row and live per-CP
    // comparison work from their first run without re-finishing
    RACE_ApiPlayerRecordThink();

    // per-player saved START fetched on join (no-op when rs_api_savedstart_get_url
    // is empty): teleports each returning player to their saved spot on their
    // first prerace spawn so they begin where they left off (savedstarts.as)
    RACE_ApiSavedStartThink();

    // per-player achievement announcements (no-op when rs_api_awards_url is
    // empty): seeds a high-water mark on join, then polls the central award
    // log and pops "Achievement unlocked" for fresh rows (awards.as)
    RACE_ApiAwardsThink();

    // the current/next tournament and its map pool (no-op when
    // rs_api_tourney_url is empty): caches the calendar so /tournament, /tmaps
    // and `callvote tourneymap` answer instantly (tournament.as)
    RACE_ApiTourneyThink();

    // replies to per-player tournament sign-ups (no-op when
    // rs_api_tourney_join_url is empty): prints the web's answer to whoever
    // typed "/tournament <code>" (tournament.as)
    RACE_ApiTourneyJoinThink();

    // 1v1 duels: presence, the reconnect grace period, and challenge expiry
    // (duel.as). Before the early-return so a duellist who drops while the
    // scoreboard is up still runs down their grace instead of the clock
    // stopping until the next map.
    RACE_DuelThink();

    // in-game WR ghost racer (no-op unless rs_wr_ghost + its URL are set); also
    // before the early-return so the ghost keeps looping while the scoreboard
    // is up
    RACE_GhostThink();

    // rotating in-game announcements from the web admin (no-op when
    // rs_api_announce_url is empty); polls/refreshes the message list and
    // broadcasts one message every rs_announce_interval seconds. Before the
    // early-return so the cadence is steady across match states, and self-gated
    // so it's silent on an empty server (announcement.as)
    RACE_ApiAnnounceThink();

    if ( match.getState() >= MATCH_STATE_POSTMATCH )
    {
        // Keep the website TV camera managed during the scoreboard window too;
        // the per-client loop below (which also runs RACE_TvDirectorThink) is
        // skipped here, so without this the cam would freeze on whoever it last
        // followed for the whole postmatch/scoreboard state, every map cycle.
        RACE_TvDirectorThink();
        return;
    }

    GENERIC_Think();

    if ( match.getState() == MATCH_STATE_PLAYTIME )
    {
        // Count only real players — the WR ghost racer and mesh bots are fake
        // clients on TEAM_PLAYERS, so numPlayers would otherwise keep autorecord
        // running forever on an otherwise-empty server.
        int realPlayers = RACE_RealPlayerCount();
        if ( realPlayers == 0 && demoRecording )
        {
            match.stopAutorecord();
            demoRecording = false;
        }
        else if ( !demoRecording && realPlayers > 0 )
        {
            match.startAutorecord();
            demoRecording = true;
        }
    }

    // Decide what an empty box does with its map (maprotate.as): join the map
    // whichever mesh server currently has players on it, or, when the mesh is
    // quiet, rotate to a fresh pool map after rs_idle_rotate_minutes. Without
    // this an idle server never leaves its current map at all: g_timelimit is 0,
    // so nothing ever ends the match to let the engine's g_maprotation/g_maplist
    // rotation fire.
    RACE_IdleRotateThink();

    // set all clients race stats
    Client@ client;
    Player@ player;

    for ( int i = 0; i < maxClients; i++ )
    {
        @client = G_GetClient( i );
        if ( client.state() < CS_SPAWNED )
            continue;

        // mirror bots are driven by the mesh layer, not the race rules
        if ( RACE_IsPuppetNum( i ) )
            continue;

        //delayed rules
        if ( rules_timestamp[i] < levelTime && rules_timestamp[i] != 0 )
        {
            RACE_ShowRules(client, 0);
            RACE_ShowIntro(client);
        }

        // disable gunblade autoattack
        client.pmoveFeatures = client.pmoveFeatures & ~PMFEAT_GUNBLADEAUTOATTACK;

        // always clear all before setting
        client.setHUDStat( STAT_PROGRESS_SELF, 0 );
        //client.setHUDStat( STAT_PROGRESS_OTHER, 0 );
        client.setHUDStat( STAT_IMAGE_SELF, 0 );
        client.setHUDStat( STAT_IMAGE_OTHER, 0 );
        client.setHUDStat( STAT_PROGRESS_ALPHA, 0 );
        client.setHUDStat( STAT_PROGRESS_BETA, 0 );
        client.setHUDStat( STAT_IMAGE_ALPHA, 0 );
        client.setHUDStat( STAT_IMAGE_BETA, 0 );
        client.setHUDStat( STAT_MESSAGE_SELF, 0 );
        client.setHUDStat( STAT_MESSAGE_OTHER, 0 );
        client.setHUDStat( STAT_MESSAGE_ALPHA, 0 );
        client.setHUDStat( STAT_MESSAGE_BETA, 0 );

        // all stats are set to 0 each frame, so it's only needed to set a stat if it's going to get a value
        @player = RACE_GetPlayer( client );

        // /showslick: refresh the icy-floor outline as the player moves. No-op
        // unless they turned it on, and self-throttled to SLICK_SCAN_INTERVAL
        // and to actually changing cell.
        player.updateSlickMarkers();
        // a racing (non-practice) player in noclip / frozen invalidates the run
        if ( player.inRace && !player.practicing && client.getEnt().health > 0
                && ( client.getEnt().moveType == MOVETYPE_NOCLIP || client.getEnt().moveType == MOVETYPE_NONE ) )
            player.runTainted = true;
        if ( player.inRace || ( player.practicing && player.recalled && client.getEnt().health > 0 ) )
        {
            if ( client.getEnt().moveType == MOVETYPE_NONE )
                client.setHUDStat( STAT_TIME_SELF, player.savedPosition().currentTime / 100 );
            else
                client.setHUDStat( STAT_TIME_SELF, player.raceTime() / 100 );
        }

        client.setHUDStat( STAT_TIME_BEST, player.best_recordTime.getFinishTime() / 100 );
        client.setHUDStat( STAT_TIME_RECORD, levelRecords[ 0 ].getFinishTime() / 100 );

        client.setHUDStat( STAT_TIME_ALPHA, -9999 );
        client.setHUDStat( STAT_TIME_BETA, -9999 );

        if ( levelRecords[ 0 ].ident.playerName.length() > 0 )
            client.setHUDStat( STAT_MESSAGE_OTHER, CS_GENERAL );
        if ( levelRecords[ 1 ].ident.playerName.length() > 0 )
            client.setHUDStat( STAT_MESSAGE_ALPHA, CS_GENERAL + 1 );
        if ( levelRecords[ 2 ].ident.playerName.length() > 0 )
            client.setHUDStat( STAT_MESSAGE_BETA, CS_GENERAL + 2 );

        player.saveRunPosition();
        player.saveGhostFrame();
        player.sampleStrafe(); // accumulate air-strafe quality during a race
        player.sampleDistance(); // accumulate distance raced during a race
        player.checkNoclipAction();
        player.checkRelease();
        player.updateMaxSpeed();
        player.detectMovementEvents(); // count wall jumps / dashes during a race
        player.checkReverseStart(); // reverse start-on-exit from a finish volume

        // hettoo: force practicemode message on spectators
        if ( client.team == TEAM_SPECTATOR )
        {
            Client@ ref = client;
            if ( ref.chaseActive && ref.chaseTarget != 0 )
                @ref = G_GetEntity( ref.chaseTarget ).client;
            if ( RACE_GetPlayer( ref ).practicing && ref.team != TEAM_SPECTATOR )
            {
                client.setHelpMessage( practiceModeMsg );
            }
            else
            {
                if ( client.getEnt().isGhosting() )
                    client.setHelpMessage( 0 );
                else
                    client.setHelpMessage( defaultMsg );
            }
        }

        // msc: temporary MAX_ACCEL replacement
        if ( frameTime > 0 )
        {
          float cgframeTime = float(frameTime)/1000;
          int base_speed = int(client.pmoveMaxSpeed);
          float base_accel = base_speed * cgframeTime;
          float speed = HorizontalSpeed( client.getEnt().velocity );
          int max_accel = int( ( sqrt( speed*speed + base_accel * ( 2 * base_speed - base_accel ) ) - speed ) / cgframeTime );
          client.setHUDStat( STAT_PROGRESS_SELF, max_accel );
        }

        Entity@ ent = @client.getEnt();
        if ( ent.client.state() >= CS_SPAWNED && ent.team != TEAM_SPECTATOR )
        {
            if ( ent.health > ent.maxHealth )
            {
                ent.health -= ( frameTime * 0.001f );
                // fix possible rounding errors
                if ( ent.health < ent.maxHealth )
                {
                    ent.health = ent.maxHealth;
                }
            }
        }
    }

    // ch : send intermediate results
    if ( ( lastRecordSent + RECORD_SEND_INTERVAL ) >= levelTime )
    {

    }

    // Drive the website TV spectator's camera server-side (after the per-client
    // loop, so its help overlay stays cleared).
    RACE_TvDirectorThink();
}

// ---------------------------------------------------------------------------
// TV auto-director (website live stream)
//
// A dedicated spectator client whose clean name equals rs_tv_name is driven
// ENTIRELY server-side, so the stream always follows the action with no
// (leak-prone) client-side console input: it is forced to spectator, its help
// overlay is cleared, and its chasecam is locked each frame onto the most
// interesting subject, in priority order:
//     a live racer  ->  any player on the server  ->  the WR ghost  ->  free-fly
// Empty rs_tv_name (the default) disables the director entirely, so normal
// servers are unaffected; the game box sets it via EXTRA_ARGS / server env.
// (rs_tv_name + RACE_IsTvClient are declared near the top of this file.)
// ---------------------------------------------------------------------------

// --- TV director state (persisted across frames for POV hysteresis) ---------
int tvCurTarget = 0;             // entnum currently shown (0 = free-fly / nobody)
uint tvTargetSince = 0;          // levelTime we locked onto tvCurTarget
const uint TV_MIN_DWELL = 2500;  // ms to hold a non-racing subject before switching

// The Client at an entity number (player entities are 1..maxClients), or null.
Client@ RACE_EntClient( int entNum )
{
    if ( entNum <= 0 || entNum > maxClients )
        return null;
    Entity@ e = @G_GetEntity( entNum );
    if ( @e is null )
        return null;
    return @e.client;
}

// The entnum the TV cam should follow, or 0 when there is no REAL player worth
// showing. Real players ONLY — never the WR ghost or mesh bots (an empty server
// shows the branded idle card instead). Among live racers, prefer the one
// deepest into their run (closest to the finish payoff); otherwise any spawned
// real player so the cam still shows someone waiting at the start line.
int RACE_TvPickTarget()
{
    Team@ team = G_GetTeam( TEAM_PLAYERS );
    int bestRacer = 0;
    uint bestRaceTime = 0;
    int anyEnt = 0;
    for ( int i = 0; @team.ent( i ) != null; i++ )
    {
        Entity@ e = @team.ent( i );
        Client@ c = @e.client;
        if ( @c is null || c.state() < CS_SPAWNED )
            continue;
        if ( RACE_IsPuppetNum( c.playerNum ) )      // ghost/mesh bots are never shown
            continue;
        if ( anyEnt == 0 )
            anyEnt = e.entNum;
        Player@ p = RACE_GetPlayer( c );
        if ( p.inRace && !p.postRace )            // actively racing = a real subject
        {
            uint rt = p.raceTime();               // deepest run = closest to finish
            if ( bestRacer == 0 || rt > bestRaceTime )
            {
                bestRacer = e.entNum;
                bestRaceTime = rt;
            }
        }
    }
    if ( bestRacer != 0 )
        return bestRacer;
    return anyEnt;                                 // 0 when no real player is on
}

// Is the entnum a valid, still-watchable REAL player right now?
bool RACE_TvTargetValid( int entNum )
{
    Client@ c = RACE_EntClient( entNum );
    if ( @c is null || c.state() < CS_SPAWNED )
        return false;
    if ( RACE_IsPuppetNum( c.playerNum ) )
        return false;
    return c.team != TEAM_SPECTATOR;
}

bool RACE_TvTargetRacing( int entNum )
{
    Client@ c = RACE_EntClient( entNum );
    if ( @c is null )
        return false;
    Player@ p = RACE_GetPlayer( c );
    return p.inRace && !p.postRace;
}

void RACE_TvDirectorThink()
{
    if ( rs_tv_name.string.length() == 0 )
        return;

    // Resolve the TV client by exact clean-name match, FIRST match only so a
    // real player who happens to share the name can't also be commandeered.
    Client@ tv = null;
    for ( int i = 0; i < maxClients; i++ )
    {
        Client@ c = @G_GetClient( i );
        if ( @c !is null && c.state() >= CS_SPAWNED && RACE_IsTvClient( c ) )
        {
            @tv = @c;
            break;
        }
    }
    if ( @tv is null )
    {
        tvCurTarget = 0;
        if ( rs_tv_pov.string.length() != 0 )
            rs_tv_pov.set( "" );
        return;
    }

    if ( tv.team != TEAM_SPECTATOR )              // keep the TV client a spectator
    {
        tv.team = TEAM_SPECTATOR;
        tv.respawn( false );
    }
    tv.setHUDStat( STAT_MESSAGE_SELF, 0 );
    tv.setHelpMessage( 0 );                       // no help overlay on the stream

    int target = RACE_TvPickTarget();

    // Hysteresis: don't strobe between subjects. Stay on the current one while it
    // is still a valid racer (follow the run to its finish); for a non-racing
    // subject, hold it until TV_MIN_DWELL has elapsed. Only then adopt the pick.
    if ( tvCurTarget != 0 && tvCurTarget != target && RACE_TvTargetValid( tvCurTarget ) )
    {
        if ( RACE_TvTargetRacing( tvCurTarget )
             || ( levelTime - tvTargetSince ) < TV_MIN_DWELL )
            target = tvCurTarget;
    }

    if ( target != tvCurTarget )
    {
        tvCurTarget = target;
        tvTargetSince = levelTime;
    }

    if ( target != 0 )
    {
        tv.chaseActive = true;
        tv.chaseTarget = target;
        // Publish who we're showing so the site can caption "watching <player>".
        Client@ subj = RACE_EntClient( target );
        String pov = ( @subj !is null ) ? RACE_CleanForServerInfo( subj.name, 31 ) : "";
        if ( pov != rs_tv_pov.string )
            rs_tv_pov.set( pov );
    }
    else
    {
        tv.chaseActive = false;                   // free-fly; unfreeze the camera
        tv.getEnt().moveType = MOVETYPE_NOCLIP;
        if ( rs_tv_pov.string.length() != 0 )
            rs_tv_pov.set( "" );
    }
}

bool pending_endmatch = false;
// Hard cap on overtime: a racer who never finishes must not hold the server
// (and its map vote) forever. levelTime when the overtime began.
const uint OVERTIME_MAX_MS = 180000; // 3 min
uint pending_endmatch_since = 0;

// The game has detected the end of the match state, but it
// doesn't advance it before calling this function.
// This function must give permission to move into the next
// state by returning true.
bool GT_MatchStateFinished( int incomingMatchState )
{
    if ( incomingMatchState == MATCH_STATE_WAITEXIT )
    {
        match.stopAutorecord();
        demoRecording = false;

        // ch : also send rest of results
        RACE_WriteTopScores();
        RACE_WriteTopScores( true ); // persist the reverse-variant board too
        RACE_UpdatePosValues();
        // script globals reset on map change: report uncounted race starts now
        RACE_FlushAllAttempts();
        // ...and settle every live duel on this map's times, for the same
        // reason: the duel state is script globals that are about to be gone.
        RACE_DuelMapEnded();

        G_CmdExecute("set g_inactivity_maxtime 90\n");
        G_CmdExecute("set g_disable_vote_remove 1\n");

        // Names come from pack contents (or the engine's scan of them), so the
        // charset gate runs at the sink: a name with ';' or '"' would otherwise
        // run as a second console command.
        if ( randmap_passed != "" )
        {
            if ( RACE_MapNameOk( randmap_passed ) )
                G_CmdExecute( "map " + randmap_passed );
            else
                G_Print( "Refusing to change to map with unsafe name\n" );
        }
    }

    if ( incomingMatchState == MATCH_STATE_POSTMATCH )
    { // msc: check for overtime
      G_CmdExecute("set g_inactivity_maxtime 5\n");
      G_CmdExecute("set g_disable_vote_remove 0\n");
      if ( Pending_AnyRacing(true) )
      {
        G_AnnouncerSound( null, G_SoundIndex( "sounds/announcer/overtime/overtime" ), GS_MAX_TEAMS, false, null );
        pending_endmatch = true;
        pending_endmatch_since = levelTime;
        return false;
      }
    }

    return true;
}

bool Pending_AnyRacing(bool respawn = false)
{
    bool any_racing = false;
    for ( int i = 0; i < maxClients; i++ )
    {
        Client@ client = G_GetClient( i );
        if ( client.state() < CS_SPAWNED )
            continue;

        // Mesh bots are remote players, not local match participants: never let
        // a mirrored racer keep the local match in overtime, and never yank a
        // bot to spectator here (consistent with GT_ThinkRules / GT_PlayerRespawn).
        if ( RACE_IsPuppetNum( i ) )
            continue;

        Player@ player = RACE_GetPlayer( client );
        if ( player.inRace && !player.postRace && client.team != TEAM_SPECTATOR )
        {
            any_racing = true;
        }
        else
        {
            if ( client.team != TEAM_SPECTATOR )
            {
                client.team = TEAM_SPECTATOR;
                if ( respawn )
                    client.respawn( false );
            }
        }
    }
    return any_racing;
}

// the match state has just moved into a new state. Here is the
// place to set up the new state rules
void GT_MatchStateStarted()
{
    // hettoo : skip warmup and countdown
    if ( match.getState() < MATCH_STATE_PLAYTIME )
    {
        match.launchState( MATCH_STATE_PLAYTIME );
        return;
    }

    switch ( match.getState() )
    {
        case MATCH_STATE_PLAYTIME:
            RACE_SetUpMatch();
            break;

        case MATCH_STATE_POSTMATCH:
            gametype.pickableItemsMask = 0;
            gametype.dropableItemsMask = 0;
            GENERIC_SetUpEndMatch();
            break;

        default:
            break;
    }
}

// the gametype is shutting down cause of a match restart or map change
void GT_Shutdown()
{
    // Persist this map's best new record into the cross-map "/lastrecs" feed
    // before the module unloads.
    lastRecords.toFile();

    // Report uncounted race starts before the module unloads (clean server
    // shutdown / restart mid-map — the WAITEXIT flush only covers map
    // changes). The native's worker drains the queued POST during library
    // shutdown, one delivery attempt per report.
    RACE_FlushAllAttempts();

    // Backstop for a server stopped MID-MAP: the WAITEXIT sweep above only runs
    // on a map change, and a duel left unconcluded is one that never reaches
    // either profile. A no-op after WAITEXIT has already settled them.
    RACE_DuelMapEnded();

    RACE_MirrorShutdown();
    RACE_GhostShutdown();
}

// The map entities have just been spawned. The level is initialized for
// playing, but nothing has yet started.
void GT_SpawnGametype()
{
    //G_Print( "numCheckpoints: " + numCheckpoints + "\n" );

    // Build the entity-finder index and apply per-entity spawn fixups. Ported
    // from hettoo/wsw-race: the addTriggering("start", .., resetWait=true) call
    // subsumes the old trigger_multiple wait-reset by walking the whole trigger
    // chain that fires the start timer.
    Cvar cm_mapHeader( "cm_mapHeader", "", 0 );

    // NOTE: do NOT entityFinder.clear() here — target_checkpoint / trigger_race_
    // checkpoint already added their "cp" entries during entity spawn (which
    // runs before this), and clearing would wipe them (leaving /position find cp
    // dead). The per-map module reload reconstructs the global finder, so stale
    // cross-map state is not an issue (matches hettoo, which never clears here).

    //TODO: fix in source, /kill should reset touch timeouts.
    for ( int i = 0; i < numEntities; i++ )
    {
        Entity@ ent = G_GetEntity(i);

        // MSC target_teleporter fix: on non-FBSP maps, clear spawnflag 1 so the
        // teleporter destination angle behaves as intended.
        if ( ent.classname == "target_teleporter" )
        {
            if ( cm_mapHeader.string != "FBSP" && ( ent.spawnFlags & 1 ) != 0 )
                ent.spawnFlags = ent.spawnFlags & ~1;
        }

        Vec3 centre = Centre( ent );

        // Record one slick surface for "/position find slick".
        if ( entityFinder.slicks.length() < 1 )
        {
            Trace slick;
            Vec3 slick_above = ent.origin;
            slick_above.z += SLICK_ABOVE;
            Vec3 slick_below = ent.origin;
            slick_below.z -= SLICK_BELOW;
            if ( slick.doTrace( slick_above, playerMins, playerMaxs, slick_below, ent.entNum, MASK_DEADSOLID ) && ( slick.surfFlags & SURF_SLICK ) > 0 )
            {
                entityFinder.add( "slick", null, slick.endPos );
            }
            else
            {
                slick_above = centre;
                slick_above.z += SLICK_ABOVE;
                slick_below = centre;
                slick_below.z -= SLICK_BELOW;
                if ( slick.doTrace( slick_above, playerMins, playerMaxs, slick_below, ent.entNum, MASK_DEADSOLID ) && ( slick.surfFlags & SURF_SLICK ) > 0 )
                    entityFinder.add( "slick", null, slick.endPos );
            }
        }

        if ( ent.classname == "target_starttimer" )
            entityFinder.addTriggering( "start", ent, false, true, null );
        else if ( ent.classname == "target_stoptimer" )
            entityFinder.addTriggering( "finish", ent, false, false, null );
        else if ( ent.classname == "info_player_deathmatch" || ent.classname == "info_player_start" )
        {
            // Un-stick spawn points embedded in the floor/geometry: if the hitbox
            // at the spawn origin starts solid, trace down and drop the spawn onto
            // the surface so the player doesn't telefrag/fall on spawn. Only acts
            // on genuinely-stuck spawns (a clear spawn is left untouched).
            Vec3 start = ent.origin;
            Vec3 end = ent.origin;
            Vec3 mins = playerMins;
            Vec3 maxs = playerMaxs;
            mins.x += HITBOX_EPSILON;
            mins.y += HITBOX_EPSILON;
            maxs.x -= HITBOX_EPSILON;
            maxs.y -= HITBOX_EPSILON;
            Trace tr;
            if ( tr.doTrace( start, mins, maxs, end, ent.entNum, MASK_DEADSOLID ) )
            {
                mins.z = 0;
                maxs.z = 0;
                start.z += playerMaxs.z;
                end.z += playerMins.z;
                if ( tr.doTrace( start, mins, maxs, end, ent.entNum, MASK_DEADSOLID ) && !tr.startSolid )
                {
                    Vec3 origin = tr.endPos;
                    origin.z -= playerMins.z;
                    ent.origin = origin;
                }
            }
        }
        else if ( ent.classname == "weapon_rocketlauncher" )
            entityFinder.addTriggering( "rl", ent, true, false, null );
        else if ( ent.classname == "weapon_grenadelauncher" )
            entityFinder.addTriggering( "gl", ent, true, false, null );
        else if ( ent.classname == "weapon_plasmagun" )
            entityFinder.addTriggering( "pg", ent, true, false, null );
        else if ( ent.classname == "trigger_push" || ent.classname == "trigger_push_velocity" )
            entityFinder.add( "push", ent, centre );
        else if ( ent.classname == "target_speed" )
            entityFinder.addTriggering( "push", ent, false, false, null );
        else if ( ent.classname == "func_door" || ent.classname == "func_door_rotating" )
            entityFinder.add( "door", ent, centre );
        else if ( ent.classname == "func_button" )
            entityFinder.add( "button", ent, centre );
        else if ( ent.classname == "misc_teleporter_dest" || ent.classname == "target_teleporter" )
            entityFinder.add( "tele", ent, centre );
    }

    // setup the checkpoints arrays sizes adjusted to numCheckpoints
    for ( int i = 0; i < maxClients; i++ )
        players[i].setupArrays( numCheckpoints + 1 );

    for ( int i = 0; i < MAX_RECORDS; i++ )
    {
        levelRecords[i].setupArrays( numCheckpoints + 1 );
        levelRecordsReversed[i].setupArrays( numCheckpoints + 1 );
    }

    RACE_LoadTopScores();
    RACE_LoadTopScores( true ); // reverse-variant board ("<map>-reversed")
    lastRecords.fromFile(); // recent-records feed: snapshot this map's current #1

    RACE_MirrorSpawnGametype();
    RACE_GhostSpawnGametype();

    // The meta map: read the tile deck packed beside the .bsp and deal the
    // first route. No-op on every other map (metamap.as).
    RACE_MetaInit();
}

float GT_VotePower( Client@ client, String& votename, bool voted, bool yes )
{
    // The TV director spectator is not a participant: zero weight keeps it
    // out of the voter tally so it can't inflate the votes needed to pass.
    if ( RACE_IsTvClient( client ) )
        return 0.0;

    Player@ player = @RACE_GetPlayer(client);
    if ( player.best_recordTime.isFinished() && voted && !yes )
    {
        return 2.0;
    }

    return 1.0;
}

// Important: This function is called before any entity is spawned, and
// spawning entities from it is forbidden. If you want to make any entity
// spawning at initialization do it in GT_SpawnGametype, which is called
// right after the map entities spawning.

void GT_InitGametype()
{
    gametype.title = "Race";
    gametype.version = "1.02";
    gametype.author = "Warsow Development Team";

    // Pure-index a (silent) sound that lives inside the client UI pak
    // (racemod_ui_v8_local.pk3, built from server/clientdata). This puts the
    // pak on the sv_pure list as a *referenced* file, so connecting clients
    // download it from this server over the game connection. The pak must NOT
    // be *pure-named: clients only fetch explicit-pure paks from the official
    // update mirror (update.warsow.gg), which is long dead.
    G_SoundIndex( "sounds/racemod/silence", true );

    // if the gametype doesn't have a config file, create it
    if ( !G_FileExists( "configs/server/gametypes/" + gametype.name + ".cfg" ) )
    {
        String config;

        // the config file doesn't exist or it's empty, create it
        config = "// '" + gametype.title + "' gametype configuration file\n"
                 + "// This config will be executed each time the gametype is started\n"
                 + "\n\n// map rotation\n"
                 + "set g_maplist \"\" // list of maps in automatic rotation\n"
                 + "set g_maprotation \"0\"   // 0 = same map, 1 = in order, 2 = random\n"
                 + "\n// game settings\n"
                 + "set g_scorelimit \"0\"\n"
                 + "set g_timelimit \"0\"\n"
                 + "set g_warmup_timelimit \"0\"\n"
                 + "set g_match_extendedtime \"0\"\n"
                 + "set g_allow_falldamage \"0\"\n"
                 + "set g_allow_selfdamage \"0\"\n"
                 + "set g_allow_teamdamage \"0\"\n"
                 + "set g_allow_stun \"0\"\n"
                 + "set g_teams_maxplayers \"0\"\n"
                 + "set g_teams_allow_uneven \"0\"\n"
                 + "set g_countdown_time \"5\"\n"
                 + "set g_maxtimeouts \"0\" // -1 = unlimited\n"
                 + "set g_challengers_queue \"0\"\n"
                 + "\necho " + gametype.name + ".cfg executed\n";

        G_WriteFile( "configs/server/gametypes/" + gametype.name + ".cfg", config );
        G_Print( "Created default config file for '" + gametype.name + "'\n" );
        G_CmdExecute( "exec configs/server/gametypes/" + gametype.name + ".cfg silent" );
    }

    gametype.spawnableItemsMask = ( IT_WEAPON | IT_AMMO | IT_ARMOR | IT_POWERUP | IT_HEALTH );
    if ( gametype.isInstagib )
        gametype.spawnableItemsMask &= ~uint( G_INSTAGIB_NEGATE_ITEMMASK );

    gametype.respawnableItemsMask = gametype.spawnableItemsMask;
    gametype.dropableItemsMask = 0;
    gametype.pickableItemsMask = ( gametype.spawnableItemsMask | gametype.dropableItemsMask );

    gametype.isTeamBased = false;
    gametype.isRace = true;
    gametype.hasChallengersQueue = false;
    gametype.maxPlayersPerTeam = 0;

    gametype.ammoRespawn = 1;
    gametype.armorRespawn = 1;
    gametype.weaponRespawn = 1;
    gametype.healthRespawn = 1;
    gametype.powerupRespawn = 1;
    gametype.megahealthRespawn = 1;
    gametype.ultrahealthRespawn = 1;

    gametype.readyAnnouncementEnabled = false;
    gametype.scoreAnnouncementEnabled = false;
    gametype.countdownEnabled = false;
    gametype.mathAbortDisabled = true;
    gametype.shootingDisabled = false;
    gametype.infiniteAmmo = true;
    gametype.canForceModels = true;
    gametype.canShowMinimap = false;
    gametype.teamOnlyMinimap = true;

    gametype.spawnpointRadius = 0;

    if ( gametype.isInstagib )
        gametype.spawnpointRadius *= 2;

    gametype.inverseScore = true;

    // set spawnsystem type
    for ( int team = TEAM_PLAYERS; team < GS_MAX_TEAMS; team++ )
        gametype.setTeamSpawnsystem( team, SPAWNSYSTEM_INSTANT, 0, 0, false );

    // Scoreboard layout. Column order/width here MUST stay in lockstep with the
    // fields Player.scoreboardEntry() emits (player.as) — the client walks both
    // in the same order, so an extra column with no matching field silently
    // shifts every value after it. "SR" is the player's global Skill Rating
    // (hrace/playerrecord.as); 40px fits its 4-digit ceiling like Ping. The client
    // derives the panel width by summing these, so the board simply gets wider.
    G_ConfigString( CS_SCB_PLAYERTAB_LAYOUT, "%n 112 %s 52 %s 32 %s 40 %t 80 %s 36 %s 48 %l 40 %s 48" );
    G_ConfigString( CS_SCB_PLAYERTAB_TITLES, "Name Clan Pos SR Time Diff Speed Ping Racing" );

    // add commands
    G_RegisterCommand( "gametype" );
    G_RegisterCommand( "gametypemenu" );
    G_RegisterCommand( "m" );
    G_RegisterCommand( "racerestart" );
    G_RegisterCommand( "kill" );
    G_RegisterCommand( "join" );
    G_RegisterCommand( "practicemode" );
    G_RegisterCommand( "noclip" );
    G_RegisterCommand( "reverse" );
    G_RegisterCommand( "showtriggers" );
    G_RegisterCommand( "showslick" );
    G_RegisterCommand( "position" );
    G_RegisterCommand( "top" );
    G_RegisterCommand( "mark" );
    G_RegisterCommand( "prerandmap" );
    G_RegisterCommand( "lastrecs" );
    G_RegisterCommand( "cps" );
    G_RegisterCommand( "maplist" );
    G_RegisterCommand( "help" );
    G_RegisterCommand( "rules" );
    G_RegisterCommand( "flag" );
    G_RegisterCommand( "lastmaps" );
    G_RegisterCommand( "savestart" );
    G_RegisterCommand( "clearstart" );
    G_RegisterCommand( "copystart" );
    G_RegisterCommand( "servers" );
    G_RegisterCommand( "hop" );
    G_RegisterCommand( "tournament" );
    G_RegisterCommand( "tourney" );
    G_RegisterCommand( "tmaps" );
    G_RegisterCommand( "tourneyvote" );
    G_RegisterCommand( "tvote" );
    G_RegisterCommand( "duel" );
    G_RegisterCommand( "seed" );
    G_RegisterCommand( "newseed" );
    G_RegisterCommand( "accept" );
    G_RegisterCommand( "decline" );
    G_RegisterCommand( "forfeit" );

    RACE_MirrorInit(); // registers "who" and "watch"
    RACE_GhostInit();

    // add votes
    G_RegisterCallvote( "randmap", "<* | pattern | strafe | slick | weapon>", "string", "Changes to a random map" );
    G_RegisterCallvote( "tourneymap", "<* | # | map | pattern>", "string", "Changes to a map from the current tournament pool" );

    // msc: practicemode message
    practiceModeMsg = G_RegisterHelpMessage(S_COLOR_CYAN + "Practicing");
    defaultMsg = G_RegisterHelpMessage(" ");

    // msc: force pk3 download — the marker version MUST match the pak built
    // in server/Dockerfile (asserted there at build time)
    G_SoundIndex( "racemod_ui_v8.txt", true );
    G_SoundIndex( "missing_tex.txt", true );

    demoRecording = false;

    G_Print( "Gametype '" + gametype.title + "' initialized\n" );
}
