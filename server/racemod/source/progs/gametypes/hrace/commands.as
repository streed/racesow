bool Cmd_GametypeMenu( Client@ client, const String &cmdString, const String &argsString, int argc )
{
    client.execGameCommand( "meop racemod_main" );
    return true;
}

bool Cmd_Gametype( Client@ client, const String &cmdString, const String &argsString, int argc )
{
    String response = "";
    Cvar fs_game( "fs_game", "", 0 );
    String manifest = gametype.manifest;

    response += "\n";
    response += "Gametype " + gametype.name + " : " + gametype.title + "\n";
    response += "----------------\n";
    response += "Version: " + gametype.version + "\n";
    response += "Author: " + gametype.author + "\n";
    response += "Mod: " + fs_game.string + ( !manifest.empty() ? " (manifest: " + manifest + ")" : "" ) + "\n";
    response += "----------------\n";

    G_PrintMsg( client.getEnt(), response );
    return true;
}

bool Cmd_CvarInfo( Client@ client, const String &cmdString, const String &argsString, int argc )
{
    GENERIC_CheatVarResponse( client, cmdString, argsString, argc );
    return true;
}

String randmap;
String randmap_passed = "";
uint randmap_time = 0;
uint randmap_matches;
const uint RANDMAP_DELAY_MIN = 80;
const uint RANDMAP_DELAY_MAX = 1100;

// Verdicts an optional layer can return for a callvote it may or may not own.
// Kept as plain ints rather than an enum so the hook signature is identical in
// the base and racesow.org implementations with no shared type to keep in step.
const int CALLVOTE_UNHANDLED = 0;   // not my vote — keep looking
const int CALLVOTE_VALID     = 1;   // mine, and allowed
const int CALLVOTE_REJECTED  = 2;   // mine, refused; the hook printed the reason

bool Cmd_CallvoteValidate( Client@ client, const String &cmdString, const String &argsString, int argc )
{
    String votename = argsString.getToken( 0 );

    // Asked exactly once per validation. See the reuse note at the else-if below:
    // an implementation may DRAW a map here, so this must not be called twice.
    int hookedVote = RACE_HookCallvoteValidate( client, votename, argsString );

    if ( votename == "randmap" )
    {
        if ( levelTime - randmap_time > RANDMAP_DELAY_MAX )
        {
            // Everything after "randmap" is the filter: a name pattern as before,
            // or a strafe / slick / weapon filter (e.g. "strafe", "slick", "rl",
            // "rl pg", "rl slick") that GetMapsByFilter resolves against the
            // scanned map table.
            String pattern = "";
            for ( int t = 1; ; t++ )
            {
                String tok = argsString.getToken( t );
                if ( tok.length() == 0 )
                    break;
                pattern += ( pattern.length() == 0 ? "" : " " ) + tok;
            }

            // Draw through the CALLER'S OWN Player, not an independent roll
            // here: randomMap() hands back the map a "/prerandmap <same filter>"
            // preview already showed this player, and only draws a fresh one
            // when there is no matching preview. Rolling here instead is what
            // made the vote offer a different map than the preview promised.
            // It applies the same current-map exclusion and prints its own
            // "No matching maps".
            Player@ player = RACE_GetPlayer( client );
            if ( @player == null )   // caller gone: nothing to offer
                return false;

            // Throttle only here, where a DRAW (a pool walk) happens, and only
            // stamp the cooldown when the draw FAILS: a failing validation starts
            // no vote, so the engine's vote cooldown never covers it, while a
            // successful one opens a vote whose ~1 s re-validations must never be
            // refused (they normally take the reuse path below anyway).
            if ( RACE_PoolWalkThrottled( client, false ) )
                return false;

            String pick = player.randomMap( pattern, false );
            if ( pick == "" )
            {
                RACE_PoolWalkStamp( client );
                return false;
            }

            randmap_matches = player.randmapMatches;
            randmap = pick;
        }

        if ( levelTime - randmap_time < RANDMAP_DELAY_MIN )
        {
            G_PrintMsg( null, S_COLOR_YELLOW + "Chosen map: " + S_COLOR_WHITE + randmap + S_COLOR_YELLOW + " (out of " + S_COLOR_WHITE + randmap_matches + S_COLOR_YELLOW + " matches)\n" );
            return true;
        }

        randmap_time = levelTime;
    }
    else if ( hookedVote != CALLVOTE_UNHANDLED )
    {
        // An optional layer owns this vote name (racesow.org: tourneymap).
        // UNHANDLED = nobody claimed it, so we fall through to "Unknown
        // callvote" below; VALID = claimed and allowed; REJECTED = claimed and
        // refused, and the hook has already told the caller why.
        //
        // Called ONCE, above, and the answer reused: the engine re-validates an
        // open vote roughly every second, and the tourneymap implementation
        // draws its map on a validate call. Asking twice here would draw twice
        // and the vote would announce one map and load another — the exact bug
        // the once-per-vote bookkeeping in that module exists to prevent.
        if ( hookedVote == CALLVOTE_REJECTED )
            return false;
    }
    else
    {
        client.printMessage( "Unknown callvote " + votename + "\n" );
        return false;
    }

    return true;
}

bool Cmd_CallvotePassed( Client@ client, const String &cmdString, const String &argsString, int argc )
{
    String votename = argsString.getToken( 0 );

    // Both take the one proven map-change path: hand the map to randmap_passed
    // and end the match, which is what actually runs `map <name>` (see
    // GT_MatchStateFinished). Each reads back its OWN pick.
    // Ownership is asked SEPARATELY from the pick, because an empty pick is a
    // real state that must still be reported. Keying "is this my vote?" off a
    // non-empty target would make a hooked vote that drew nothing look like a
    // vote nobody owns, and it would fall silently past the error below —
    // passing a vote that changes nothing and says nothing.
    bool hookOwns = RACE_HookOwnsCallvote( votename );
    if ( votename == "randmap" || hookOwns )
    {
        String target = hookOwns ? RACE_HookCallvotePassedTarget( votename ) : randmap;

        // Nothing drawn means nothing to change to. Ending the match anyway
        // would kick everyone to the intermission and reload the same map,
        // which reads as "the vote passed and broke the server" — say so
        // instead and leave the race alone.
        if ( target.length() == 0 )
        {
            G_PrintMsg( null, S_COLOR_RED + "The vote passed but no map was chosen - nothing changed.\n" );
            return false;
        }

        randmap_passed = target;
        match.launchState( MATCH_STATE_POSTMATCH );
    }

    return true;
}

const int MAX_FLOOD_MESSAGES = 32;

bool Cmd_PrivateMessage( Client@ client, const String &cmdString, const String &argsString, int argc )
{
    if ( client.muted > 0 )
    {
        G_PrintMsg( client.getEnt(), "You are muted.\n" );
        return false;
    }

    Player@ player = RACE_GetPlayer( client );
    if ( player.messageLock > realTime )
    {
        G_PrintMsg( client.getEnt(), "You can't talk for " + ( ( player.messageLock - realTime ) / 1000 ) + " more seconds.\n" );
        return false;
    }

    String pattern = argsString.getToken( 0 );
    Player@[] matches = RACE_MatchPlayers( pattern );
    if ( matches.length() == 0 )
    {
        G_PrintMsg( client.getEnt(), "No players matched.\n" );
        return false;
    }
    else if ( matches.length() > 1 )
    {
        G_PrintMsg( client.getEnt(), "Multiple players matched.\n" );
        return false;
    }

    String message = "";
    String token;
    int i = 1;
    do
    {
        token = argsString.getToken( i );
        if ( i++ > 1 )
            message += " ";
        message += token;
    }
    while ( token != "" );

    if ( i == 2 )
    {
        G_PrintMsg( client.getEnt(), "Empty message.\n" );
        return false;
    }

    Cvar maxMessages( "g_floodprotection_messages", "", 0 );
    Cvar maxMessageTime( "g_floodprotection_seconds", "", 0 );
    // 0 disables flood protection (stock engine semantics) and anything above
    // the window size would index messageTimes out of bounds — clamp both.
    int floodCount = maxMessages.integer;
    if ( floodCount > int( MAX_FLOOD_MESSAGES ) )
        floodCount = int( MAX_FLOOD_MESSAGES );
    if ( floodCount > 0 )
    {
        uint ref = player.messageTimes[MAX_FLOOD_MESSAGES - floodCount];
        if ( ref > 0 && ref + uint( maxMessageTime.integer * 1000 ) > realTime )
        {
            Cvar lockTime( "g_floodprotection_delay", "", 0 );
            player.messageLock = realTime + lockTime.integer * 1000;
            G_PrintMsg( client.getEnt(), "Flood protection: You can't talk for " + lockTime.integer + " seconds.\n" );
            return false;
        }
    }

    G_PrintMsg( matches[0].client.getEnt(), client.name + S_COLOR_MAGENTA + " >>> " + S_COLOR_WHITE + message + "\n" );
    if ( matches[0].firstMessage )
    {
        G_PrintMsg( matches[0].client.getEnt(), "Use /m with part of the player name to reply.\n" );
        matches[0].firstMessage = false;
    }
    G_PrintMsg( client.getEnt(), matches[0].client.name + S_COLOR_MAGENTA + " <<< " + S_COLOR_WHITE + message + "\n" );

    for ( i = 0; i < MAX_FLOOD_MESSAGES - 1; i++ )
        player.messageTimes[i] = player.messageTimes[i + 1];
    player.messageTimes[MAX_FLOOD_MESSAGES - 1] = realTime;

    return true;
}

bool Cmd_RaceRestart( Client@ client, const String &cmdString, const String &argsString, int argc )
{
    Player@ player = RACE_GetPlayer( client );

    // for accuracy, reset scores.
    target_score_init( client );

    if ( pending_endmatch || match.getState() >= MATCH_STATE_POSTMATCH )
    {
        if ( !( player.inRace || player.postRace ) )
            return true;
    }

    player.cancelRace();

    // Player metric: a deliberate run reset. Only the explicit restart commands
    // by a racer count — a spectator's /join (which also routes here) is a team
    // change, not a restart.
    if ( ( cmdString == "kill" || cmdString == "racerestart" )
            && client.team != TEAM_SPECTATOR )
        RACE_Restarted( client );

    if ( player.practicing && client.team != TEAM_SPECTATOR )
    {
        Entity@ ent = client.getEnt();
        // Un-freeze a recall-held (MOVETYPE_NONE) player inline; routing through
        // toggleNoclip() here would spuriously print "Noclip mode disabled."
        if ( ent.moveType == MOVETYPE_NONE )
        {
            ent.moveType = MOVETYPE_PLAYER;
            player.release = 0;
            player.client.selectWeapon( player.noclipWeapon );
            player.noclipBackup.saved = false;
        }

        if ( ent.health >= 0 && player.loadPosition( "", Verbosity_Silent ) )
        {
            player.noclipWeapon = player.savedPosition().weapon;
            // A position saved at a standstill (0 speed) would strand the player;
            // respawn instead so the run can actually start.
            if ( player.getSpeed() == 0 )
                client.respawn( false );
        }
        else
            client.respawn( false );

        if ( ent.moveType == MOVETYPE_NOCLIP )
            ent.velocity = Vec3();

        // Recall delay: freeze a recalled restart (unless a respawn above already
        // froze it via GT_PlayerRespawn) so walljump/dash starts stay consistent.
        if ( player.recalled && ent.moveType != MOVETYPE_NONE )
        {
            ent.moveType = MOVETYPE_NONE;
            player.noclipWeapon = ent.client.pendingWeapon; // for manual-unfreeze restore
            player.release = player.recallHold;
        }
    }
    else
    {
        if ( client.team == TEAM_SPECTATOR )
        {
            client.team = TEAM_PLAYERS;
            G_PrintMsg( null, client.name + S_COLOR_WHITE + " joined the " + G_GetTeam( client.team ).name + S_COLOR_WHITE + " team.\n" );
        }
        client.respawn( false );
    }

    return true;
}

bool Cmd_Practicemode( Client@ client, const String &cmdString, const String &argsString, int argc )
{
    RACE_GetPlayer( client ).togglePracticeMode();
    return true;
}

bool Cmd_Noclip( Client@ client, const String &cmdString, const String &argsString, int argc )
{
    Player@ player = RACE_GetPlayer( client );
    return player.toggleNoclip();
}

// /reverse — race the map backwards. Enabling it teleports you to just outside
// the map's FINISH line (your reverse start) and drops you into a fine-tune
// noclip; leaving the noclip (/noclip, or /reverse again) locks that spot in as
// your spawn. Crossing the finish line then starts the timed run and crossing
// the START line finishes it, recorded to the "<map>-reversed" level entirely
// separate from normal times. "/reverse off" (or /reverse while armed) forces
// it off.
bool Cmd_Reverse( Client@ client, const String &cmdString, const String &argsString, int argc )
{
    Player@ player = RACE_GetPlayer( client );
    String action = argsString.getToken( 0 ).tolower();

    if ( player.inRace )
    {
        client.printMessage( S_COLOR_RED + "Finish or /racerestart before toggling reverse mode.\n" );
        return false;
    }

    if ( action == "off" )
    {
        if ( player.reversed )
            return player.disableReverse();
        client.printMessage( "Reverse mode is already off.\n" );
        return false;
    }

    if ( !player.reversed )
        return player.enableReverse();   // OFF -> SETUP (teleport + fine-tune noclip)
    else if ( player.reverseSetup )
        return player.finalizeReverse(); // SETUP -> ARMED (leave noclip, save spawn)
    else
        return player.disableReverse();  // ARMED -> OFF
}

// /showtriggers — toggle per-player beacons marking the start and finish trigger
// planes, so it's obvious where to cross (especially the finish, which is the
// reverse start). Visible only to the player who ran the command.
bool Cmd_ShowTriggers( Client@ client, const String &cmdString, const String &argsString, int argc )
{
    return RACE_GetPlayer( client ).toggleTriggerMarkers();
}

// /showslick — toggle an outline around the slick (icy) floor near the player,
// so it's obvious where you will and won't keep your grip. Off by default;
// visible only to the player who ran the command.
bool Cmd_ShowSlick( Client@ client, const String &cmdString, const String &argsString, int argc )
{
    return RACE_GetPlayer( client ).toggleSlickMarkers();
}

bool Cmd_Position( Client@ client, const String &cmdString, const String &argsString, int argc )
{
    String action = argsString.getToken( 0 );
    Player@ player = RACE_GetPlayer ( client );
    if ( action == "save" )
        return player.savePosition( argsString.getToken( 1 ) );
    else if ( action == "load" )
        return player.loadPosition( argsString.getToken( 1 ), Verbosity_Verbose );
    else if ( action == "list" )
    {
        player.listPositions();
        return true;
    }
    else if ( action == "find" )
        return player.findPosition( argsString.getToken( 1 ).tolower(), argsString.getToken( 2 ).tolower() );
    else if ( action == "join" )
        return player.joinPosition( argsString.getToken( 1 ) );
    else if ( action == "recall" )
    {
        String option = argsString.getToken( 1 ).tolower();
        if ( option == "exit" )
            return player.recallExit();
        else if ( option == "steal" )
            return player.recallSteal();
        else if ( option == "best" )
        {
            String pattern = argsString.getToken( 2 );
            return player.recallBest( pattern );
        }
        else if ( option == "current" )
            return player.recallCurrent( argsString.getToken( 2 ) );
        else if ( option == "fake" )
            return player.recallFake( uint( argsString.getToken( 2 ).toInt() ) );
        else if ( option == "interval" )
            return player.recallInterval( argsString.getToken( 2 ) );
        else if ( option == "delay" )
            return player.recallDelay( argsString.getToken( 2 ) );
        else if ( option == "extend" )
            return player.recallExtend( argsString.getToken( 2 ).tolower() );
        else if ( option == "start" )
            return player.recallStart();
        else if ( option == "end" )
            return player.recallEnd();
        else if ( option.substr( 0, 2 ) == "cp" )
        {
            int cp = option.substr( 2 ).toInt();
            return player.recallCheckpoint( cp );
        }
        else if ( option == "rl" || option == "pg" || option == "gl" )
        {
            uint weapon = 0;
            if ( option == "rl" )
                weapon = WEAP_ROCKETLAUNCHER;
            if ( option == "pg" )
                weapon = WEAP_PLASMAGUN;
            if ( option == "gl" )
                weapon = WEAP_GRENADELAUNCHER;
            return player.recallWeapon( weapon );
        }
        else
            return player.recallPosition( option.toInt() );
    }
    else if ( action == "speed" && argsString.getToken( 1 ) != "" )
    {
        String speedStr = argsString.getToken( 1 );
        return player.positionSpeed( speedStr, argsString.getToken( 2 ) );
    }
    else if ( action == "clear" )
        return player.clearPosition( argsString.getToken( 1 ) );
    else
    {
        G_PrintMsg( client.getEnt(), "position <save [name] | load [name] | list | find <type> [info] | join <player> | speed <value> [name] | recall <offset> | clear [name]>\n" );
        G_PrintMsg( client.getEnt(), "Rewind and retry your last run: " + S_COLOR_YELLOW + "/help position recall" + S_COLOR_WHITE + "\n" );
        return false;
    }
}

bool Cmd_Mark( Client@ client, const String &cmdString, const String &argsString, int argc )
{
    return RACE_GetPlayer( client ).setMarker( argsString.getToken( 0 ) );
}

bool Cmd_PreRandmap( Client@ client, const String &cmdString, const String &argsString, int argc )
{
    if ( RACE_PoolWalkThrottled( client ) )
        return false;
    Player@ player = RACE_GetPlayer( client );
    // The whole argument is the filter: a name pattern as before, or a strafe /
    // weapon filter (e.g. "strafe", "rl", "rl pg") resolved via GetMapsByFilter.
    String pattern = "";
    for ( int t = 0; ; t++ )
    {
        String tok = argsString.getToken( t );
        if ( tok.length() == 0 )
            break;
        pattern += ( pattern.length() == 0 ? "" : " " ) + tok;
    }
    if ( pattern == "" )
    {
        client.printMessage( "Usage: /prerandmap <* | pattern | strafe | weapon...>\n" );
        return false;
    }

    String result = player.randomMap( pattern, true );
    if ( result == "" )
        return false;

    // Which map was drawn, THEN its board. The board now comes from the central
    // API and so arrives a moment later, on a subsequent frame — printing the
    // "Chosen map" line first keeps the two in a sensible order instead of
    // wrapping it around a gap.
    client.printMessage( S_COLOR_YELLOW + "Chosen map: " + S_COLOR_WHITE + result + S_COLOR_YELLOW + " (out of " + S_COLOR_WHITE + player.randmapMatches + S_COLOR_YELLOW + " matches)\n" );
    RACE_ShowMapTop( client, result.tolower() );
    return true;
}

bool Cmd_LastRecs( Client@ client, const String &cmdString, const String &argsString, int argc )
{
    return lastRecords.show( client.getEnt() );
}

// On-demand per-checkpoint splits for your current/last run (vs personal best
// and the server record). Reuses RecordTime.report(), the same proven display
// shown automatically on finish/kill.
bool Cmd_CPs( Client@ client, const String &cmdString, const String &argsString, int argc )
{
    Player@ player = RACE_GetPlayer( client );
    // Re-derive checkpoint order from times (robust to a recall/load having
    // mutated currentCheckpoint) before checking/printing.
    player.current_recordTime.deduceCheckpointOrder();
    if ( player.current_recordTime.checkpoint_order[ 0 ] == UINT_MAX )
    {
        client.printMessage( S_COLOR_RED + "No checkpoint splits recorded for your current run.\n" );
        return true;
    }
    player.current_recordTime.report( player );
    return true;
}

// Where "/top" points players to see the full leaderboards. Admin-overridable
// (e.g. a self-hosted stats site); defaults to the historical livesow address.
Cvar race_toplists( "race_toplists", "http://livesow.net/race", CVAR_ARCHIVE );

// Print another map's top board to one player. Shared by "/top <map>" and
// "/prerandmap"; the RECORDS are supplied by the caller, which is what decides
// where they came from — see RACE_ShowMapTop.
//
// A handle rather than "const RecordTime[] &in": RecordTime's accessors are not
// declared const, so a const array reference could not call isFinished() or
// getFinishTime() on its elements. RecordTime[]@ is the form RACE_Records
// already returns and indexes, so it is known to compile on both engines — and
// this file only finds that out at server boot.
void RACE_RenderMapTop( Client@ client, const String &in mapName, RecordTime[]@ records )
{
    if ( @records == null || records.length() == 0 || !records[ 0 ].isFinished() )
    {
        client.printMessage( S_COLOR_RED + "No records found for map \"" + mapName + "\".\n" );
        return;
    }

    RecordTime@ mapTop = records[ 0 ];
    client.printMessage( S_COLOR_WHITE + "Top records for " + S_COLOR_YELLOW + mapName.tolower() + S_COLOR_WHITE + ":\n" );

    Table maptable( "r r r l l" );
    int shown = ( int( records.length() ) < DISPLAY_RECORDS ) ? int( records.length() ) : DISPLAY_RECORDS;
    for ( int i = 0; i < shown; i++ )
    {
        RecordTime@ record = records[ i ];
        if ( record.isFinished() )
        {
            maptable.addCell( ( i + 1 ) + "." );
            maptable.addCell( S_COLOR_GREEN + RACE_TimeToString( record.getFinishTime() ) );
            maptable.addCell( S_COLOR_YELLOW + "[+" + RACE_TimeToString( record.getFinishTime() - mapTop.getFinishTime() ) + "]" );
            maptable.addCell( S_COLOR_WHITE + record.ident.playerName );
            if ( record.ident.login != "" )
                maptable.addCell( "(" + S_COLOR_YELLOW + record.ident.login + S_COLOR_WHITE + ")" );
            else
                maptable.addCell( "" );
        }
    }
    uint maprows = maptable.numRows();
    for ( uint i = 0; i < maprows; i++ )
        client.printMessage( maptable.getRow( i ) + "\n" );
}

// Show another map's board without loading that map.
//
// The central database is the source of truth for records — it holds every
// server's finishes, while this server's topscores/race/<map>.txt holds only
// what THIS box has seen, and for a map it has not hosted lately that file is
// usually absent entirely. So the API is asked first (asynchronously, since the
// game frame must never block on the network) and the local file is the
// fallback for a server with no central API configured, which is the only board
// such a server has. RACE_ApiMapTopRequest returns false when it cannot take
// the request, and then the answer comes from disk exactly as before.
//
// The map name reaches a URL and, on the fallback path, a FILE NAME, and via
// "/top <map>" it is typed by a player — so it is gated here, on the one
// chokepoint both paths pass through, with the same allowlist the natives
// apply. /prerandmap gets the gate too: its names come from the engine's own
// map list, and all 4,257 installed packs satisfy the allowlist, so nothing
// real is refused. Refusing early also beats the generic "no records" a
// nonsense name would otherwise produce.
void RACE_ShowMapTop( Client@ client, const String &in mapName )
{
    if ( !RACE_MapNameOk( mapName ) )
    {
        client.printMessage( S_COLOR_RED + "That is not a valid map name.\n" );
        return;
    }

    if ( RACE_ApiMapTopRequest( client, mapName ) )
        return; // answered asynchronously by RACE_ApiMapTopThink

    RecordTime[] local = RACE_ReadTopScoresFile( mapName );
    RACE_RenderMapTop( client, mapName, @local );
}

bool Cmd_Top( Client@ client, const String &cmdString, const String &argsString, int argc )
{
    // "/top <map>": inspect another map's board without loading it. The records
    // are fetched from the central API (or, with no API configured, read from
    // that map's topscores file) into a scratch array, so the live level board
    // and HUD are untouched either way.
    String mapName = argsString.getToken( 0 );
    if ( mapName != "" )
    {
        RACE_ShowMapTop( client, mapName );
        return true;
    }

    // Show the board matching the player's current mode: a reversed racer's
    // "/top" reflects the "<map>-reversed" leaderboard.
    RecordTime[]@ levelRecords = RACE_Records( RACE_GetPlayer( client ).reversed );
    RecordTime@ top = levelRecords[ 0 ];
    if ( !top.isFinished() )
    {
        client.printMessage( S_COLOR_RED + "No records yet.\n" );
    }
    else
    {
        Table table( "r r r l l" );
        for ( int i = 0; i < DISPLAY_RECORDS; i++ )
        {
            RecordTime@ record = levelRecords[i];
            if ( record.isFinished() )
            {
                table.addCell( ( i + 1 ) + "." );
                table.addCell( S_COLOR_GREEN + RACE_TimeToString( record.getFinishTime() ) );
                table.addCell( S_COLOR_YELLOW + "[+" + RACE_TimeToString( record.getFinishTime() - top.getFinishTime() ) + "]" );
                table.addCell( S_COLOR_WHITE + record.ident.playerName );
                if ( record.ident.login != "" )
                    table.addCell( "(" + S_COLOR_YELLOW + record.ident.login + S_COLOR_WHITE + ")" );
                else
                    table.addCell( "" );
            }
        }
        uint rows = table.numRows();
        for ( uint i = 0; i < rows; i++ )
            client.printMessage( table.getRow( i ) + "\n" );
    }

    return true;
}

const uint MAPS_PER_PAGE = 30;
uint[] maplist_page( maxClients );

bool Cmd_Maplist( Client@ client, const String &cmdString, const String &argsString, int argc )
{
    String arg1 = argsString.getToken( 0 ).tolower();
    String arg2 = argsString.getToken( 1 ).tolower();
    uint old_page = maplist_page[client.playerNum];
    int page;
    int last_page;

    if ( arg1 == "" )
    {
        client.printMessage( "maplist <* | pattern> [<page# | prev | next>]\n" );
        return false;
    }

    if ( RACE_PoolWalkThrottled( client ) )
        return false;

    String pattern = arg1;

    if ( arg2 == "next" )
        page = old_page + 1;
    else if ( arg2 == "prev" )
        page = old_page - 1;
    else if ( arg2.isNumeric() )
        page = arg2.toInt() - 1;
    else if ( arg2 == "" )
        page = 0;
    else
    {
        client.printMessage( "Page must be a number, \"prev\" or \"next\".\n" );
        return false;
    }

    String[] maps = GetMapsByPattern( pattern );

    if ( maps.length() == 0 )
    {
        client.printMessage( "No matching maps\n" );
        return false;
    }

    Table maplist("l l l");

    last_page = maps.length() / MAPS_PER_PAGE;

    if ( page < 0 || page > last_page )
    {
        client.printMessage( "Page doesn't exist.\n" );
        return false;
    }
    maplist_page[client.playerNum] = page;

    uint start = MAPS_PER_PAGE * page;
    uint end = MAPS_PER_PAGE * ( page + 1 );
    if ( end > maps.length() )
    end = maps.length();

    for ( uint i = start; i < end; i++ )
    {
        if ( i >= maps.length() )
            break;
        maplist.addCell( S_COLOR_WHITE + maps[i] );
    }

    client.printMessage( S_COLOR_YELLOW + "Found " + S_COLOR_WHITE + maps.length() + S_COLOR_YELLOW + " maps" +
    S_COLOR_WHITE + " (" + (start+1) + "-" + end + "), " + S_COLOR_YELLOW + "page " + S_COLOR_WHITE + (page+1) + "/" + (last_page+1) + "\n" );

    for ( uint i = 0; i < maplist.numRows(); i++ )
        client.printMessage( maplist.getRow(i) + "\n" );

    return true;
}

bool Cmd_Help( Client@ client, const String &cmdString, const String &argsString, int argc )
{
    String command = argsString.getToken( 0 ).tolower();
    String subcommand = argsString.getToken( 1 ).tolower();

    if ( command == "" )
    {
        Table cmdlist( S_COLOR_YELLOW + "l " + S_COLOR_WHITE + "l" );
        cmdlist.addCell( "/kill /racerestart" );
        cmdlist.addCell( "Respawns you." );

        cmdlist.addCell( "/practicemode" );
        cmdlist.addCell( "Toggles between race and practicemode." );

        cmdlist.addCell( "/noclip" );
        cmdlist.addCell( "Lets you move freely through the world whilst in practicemode." );

        cmdlist.addCell( "/reverse" );
        cmdlist.addCell( "Race the map in reverse (finish->start); teleports you to the start, recorded separately." );

        cmdlist.addCell( "/showtriggers" );
        cmdlist.addCell( "Toggle markers showing the start and finish trigger planes (only you see them)." );

        cmdlist.addCell( "/showslick" );
        cmdlist.addCell( "Toggle an outline around the slick (icy) floor near you (only you see it)." );

        cmdlist.addCell( "/position save" );
        cmdlist.addCell( "Saves your position including your weapons as the new spawn position." );

        cmdlist.addCell( "/position load" );
        cmdlist.addCell( "Teleports you to your saved position." );

        cmdlist.addCell( "/position speed" );
        cmdlist.addCell( "Sets the speed at which you spawn in practicemode." );

        cmdlist.addCell( "/position clear" );
        cmdlist.addCell( "Resets your weapons and spawn position to their defaults." );

        cmdlist.addCell( "/position recall" );
        cmdlist.addCell( "Rewind through your last run and retry from any point (practicemode). /help position recall" );

        cmdlist.addCell( "/top <map>" );
        cmdlist.addCell( "Shows the top record times for the current map, or the given map." );

        cmdlist.addCell( "/mark <player>" );
        cmdlist.addCell( "Places a marker at your position (or copies another player's marker)." );

        cmdlist.addCell( "/m" );
        cmdlist.addCell( "Lets you send a private message." );

        cmdlist.addCell( "/prerandmap <*|pattern>" );
        cmdlist.addCell( "Previews a random map (and its top scores) matching a pattern." );

        cmdlist.addCell( "/lastrecs" );
        cmdlist.addCell( "Shows the most recent records set on this server across maps." );

        cmdlist.addCell( "/lastmaps" );
        cmdlist.addCell( "Shows the maps most recently played across the network." );

        cmdlist.addCell( "/cps" );
        cmdlist.addCell( "Shows your per-checkpoint splits vs your PB and the server record." );

        cmdlist.addCell( "/racedemolist, /racedemoget <#>" );
        cmdlist.addCell( "List the players' saved runs on this map and download one. /help racedemolist" );

        cmdlist.addCell( "/demolist, /demoget <#>" );
        cmdlist.addCell( "List this server's own match recordings and download one." );

        cmdlist.addCell( "/maplist" );
        cmdlist.addCell( "Lets you search available maps." );

        cmdlist.addCell( "/callvote map" );
        cmdlist.addCell( "Calls a vote for the specified map." );

        cmdlist.addCell( "/callvote randmap" );
        cmdlist.addCell( "Calls a vote for a random map in the current mappool." );

        cmdlist.addCell( "/meshvote <map|*|sync>" );
        cmdlist.addCell( "Vote to change ALL mesh servers together - to a map, a random one, or another server's map." );

        cmdlist.addCell( "/servers, /hop <#>" );
        cmdlist.addCell( "List the other Racesow servers for your game (live map + players) and jump to one." );

        cmdlist.addCell( "/flag <reason>" );
        cmdlist.addCell( "Flags the current map for moderator review (broken, offensive, etc.)." );

        cmdlist.addCell( "/savestart /clearstart" );
        cmdlist.addCell( "Save (or forget) a personal spawn spot for this map that you keep across rejoins." );

        cmdlist.addCell( "/copystart <player>" );
        cmdlist.addCell( "Start where another player on the server starts (this session only)." );

        cmdlist.addCell( "/duel <player>" );
        cmdlist.addCell( "Challenge someone to a 1v1 on this map - fastest time wins. /help duel" );

        cmdlist.addCell( "/accept /decline" );
        cmdlist.addCell( "Answer a duel challenge someone sent you." );

        cmdlist.addCell( "/forfeit" );
        cmdlist.addCell( "Concede the duel you are in." );

        // Optional layers add their own rows here. A base build adds none, so a
        // server without the racesow.org overlay does not advertise commands
        // that would answer "unknown command".
        RACE_HookHelpList( cmdlist );

        for ( uint i = 0; i < cmdlist.numRows(); i++ )
            client.printMessage( cmdlist.getRow(i) + "\n" );

        client.printMessage( S_COLOR_WHITE + "use " + S_COLOR_YELLOW + "/help <cmd> " + S_COLOR_WHITE + "for additional information." + "\n");
    }
    else if ( command == "m" )
    {
        client.printMessage( S_COLOR_YELLOW + "/m name message" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Sends a private message to the player whose name matches." + "\n" );
    }
    else if ( command == "kill" || command == "racerestart" )
    {
        client.printMessage( S_COLOR_YELLOW + "/kill /racerestart" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Respawns you. I mean srsly.. that's it." + "\n" );
    }
    else if ( command == "practicemode" )
    {
        client.printMessage( S_COLOR_YELLOW + "/practicemode" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Toggles between race and practicemode. Race mode is the only mode in which your time will" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  be recorded. Practicemode is used to practice specific parts of the map. Some commands are" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  restricted to practicemode." + "\n" );
    }
    else if ( command == "noclip" )
    {
        client.printMessage( S_COLOR_YELLOW + "/noclip" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Lets you move freely through the world whilst in practicemode. Use this command to get more" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  control over your position when using /position save. Only works in practicemode." + "\n" );
    }
    else if ( command == "reverse" )
    {
        client.printMessage( S_COLOR_YELLOW + "/reverse" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Race the course backwards. Running /reverse teleports you to just outside the map's FINISH" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  line (your reverse start) and drops you into noclip to fine-tune the spot. Leave noclip" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  (/noclip, or /reverse again) to lock it in as your spawn, then cross the finish to start the" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  timer, run the checkpoints in reverse, and cross the START line to finish. Prejump rules" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  still apply. Reverse times are recorded separately as '<map>-reversed'. /reverse off cancels." + "\n" );
    }
    else if ( command == "showtriggers" )
    {
        client.printMessage( S_COLOR_YELLOW + "/showtriggers" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Toggles translucent markers at the centre of the start and finish trigger planes, so you can" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  see where to cross (handy for reverse mode, where the finish is your start). Only you see them." + "\n" );
    }
    else if ( command == "showslick" )
    {
        client.printMessage( S_COLOR_YELLOW + "/showslick" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Outlines the slick (icy) floor around you in cyan, so you can see exactly where you lose grip" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  before you slide off it. Off by default, follows you as you move, and only you see it." + "\n" );
    }
    else if ( command == "position" && subcommand == "save" )
    {
        client.printMessage( S_COLOR_YELLOW + "/position save" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Saves your position including your weapons as the new spawn position. You can save a separate" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  position for prerace and practicemode, depending on which mode you are in when using the command." + "\n" );
        client.printMessage( S_COLOR_WHITE + "  Note: Using this command during race will save your position for practicemode." + "\n" );
    }
    else if ( command == "position" && subcommand == "load" )
    {
        client.printMessage( S_COLOR_YELLOW + "/position load" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Teleports you to your saved position depending on which mode you are in." + "\n" );
        client.printMessage( S_COLOR_WHITE + "  Note: This command does not work during race." + "\n" );
    }
    // Topics owned by an optional layer (racesow.org: /tournament, /tmaps,
    // /tourneyvote). Checked before the base topics so an overlay can also
    // document a command it added; a base build answers false to everything and
    // the chain carries on unchanged.
    else if ( RACE_HookHelpTopic( client, command ) )
    {
    }
    else if ( command == "position" && subcommand == "find" )
    {
        client.printMessage( S_COLOR_YELLOW + "/position find <start|finish|rl|gl|pg|push|door|button|cp|tele|slick> [info]" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Teleports you to a notable map entity; repeat to cycle through matches. With no type," + "\n" );
        client.printMessage( S_COLOR_WHITE + "  prints map stats. Add 'info' to print entity details instead of teleporting." + "\n" );
    }
    else if ( command == "position" && subcommand == "join" )
    {
        client.printMessage( S_COLOR_YELLOW + "/position join <player>" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Teleports you to a live player's current position (practicemode/spectator only)." + "\n" );
    }
    else if ( command == "mark" )
    {
        client.printMessage( S_COLOR_YELLOW + "/mark <player>" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Drops a marker dummy at your position as a visual reference. With a player name," + "\n" );
        client.printMessage( S_COLOR_WHITE + "  copies that player's marker instead. Use /mark with no marker set to clear it." + "\n" );
    }
    else if ( command == "prerandmap" )
    {
        client.printMessage( S_COLOR_YELLOW + "/prerandmap <*|pattern>" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Previews a random map matching the pattern (use * for any) and shows its top scores." + "\n" );
    }
    else if ( command == "lastrecs" )
    {
        client.printMessage( S_COLOR_YELLOW + "/lastrecs" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Shows the most recent records set on this server (across maps), with who beat whom." + "\n" );
    }
    else if ( command == "lastmaps" )
    {
        client.printMessage( S_COLOR_YELLOW + "/lastmaps" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Shows the last maps played across the network, most recent first." + "\n" );
    }
    else if ( command == "cps" )
    {
        client.printMessage( S_COLOR_YELLOW + "/cps" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Shows your per-checkpoint split times for the current run, compared to your" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  personal best and the server record." + "\n" );
    }
    else if ( command == "savestart" || command == "clearstart" )
    {
        client.printMessage( S_COLOR_YELLOW + "/savestart" + S_COLOR_WHITE + " and " + S_COLOR_YELLOW + "/clearstart" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- /savestart marks your current prerace spot as your personal start for this map, saved to your" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  account so you spawn there whenever you rejoin. In reverse it saves your reverse start instead." + "\n" );
        client.printMessage( S_COLOR_WHITE + "  /clearstart forgets it for the direction you're in. Run both before a race (use /kill first)." + "\n" );
    }
    else if ( command == "copystart" )
    {
        client.printMessage( S_COLOR_YELLOW + "/copystart <player>" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Spawns you where another player on the server starts and makes that your start for now, so every" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  /kill returns there. It copies their saved start, or where they're standing before a run. Not saved" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  - it lasts until you rejoin or the map changes, and you must both race the same direction. Use" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  /savestart if you want to keep it." + "\n" );
    }
    else if ( command == "servers" || command == "hop" )
    {
        client.printMessage( S_COLOR_YELLOW + "/servers" + S_COLOR_WHITE + " and " + S_COLOR_YELLOW + "/hop <# | name>" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- /servers lists the other Racesow servers for your game (Warsow or Warfork) with each one's" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  live map and player count. /hop <#> (the list number) or /hop <name> jumps you straight there;" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  it also prints the connect address in case your client doesn't switch automatically." + "\n" );
    }
    else if ( command == "meshvote" || command == "mv" )
    {
        client.printMessage( S_COLOR_YELLOW + "/meshvote <map | * | pattern* | rl|strafe|...>" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Starts a vote to change EVERY peered server to the same map at once. Give a map name, or " + S_COLOR_YELLOW + "*" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  for a random installed map, " + S_COLOR_YELLOW + "pat*" + S_COLOR_WHITE + " for a random name match, or a weapon/strafe filter (" + S_COLOR_YELLOW + "rl" + S_COLOR_WHITE + ", " + S_COLOR_YELLOW + "strafe" + S_COLOR_WHITE + "," + "\n" );
        client.printMessage( S_COLOR_WHITE + "  " + S_COLOR_YELLOW + "rl pg" + S_COLOR_WHITE + ") for a random map that plays that way - same selection as " + S_COLOR_YELLOW + "callvote randmap" + S_COLOR_WHITE + "." + "\n" );
        client.printMessage( S_COLOR_YELLOW + "/meshvote sync <server tag | /who number>" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Vote to move ALL servers onto whatever map that server is currently running (great for regrouping)." + "\n" );
        client.printMessage( S_COLOR_YELLOW + "/meshvote yes | no | status | cancel" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Cast your vote, show the live tally, or (starter only) cancel. Only one mesh vote runs at a time." + "\n" );
    }
    else if ( command == "position" && subcommand == "speed" )
    {
        client.printMessage( S_COLOR_YELLOW + "/position speed <value>" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Example: /position speed 1000 - Sets your spawn speed to 1000." + "\n" );
        client.printMessage( S_COLOR_WHITE + "  Sets the speed at which you spawn in practicemode. This does not affect prerace speed." + "\n" );
        client.printMessage( S_COLOR_WHITE + "  Use /position speed 0 to reset. Note: You don't get spawn speed while in noclip mode." + "\n" );
    }
    else if ( command == "position" && subcommand == "clear" )
    {
        client.printMessage( S_COLOR_YELLOW + "/position clear" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Resets your weapons and spawn position to their defaults." + "\n" );
    }
    else if ( command == "position" && subcommand == "recall" )
    {
        client.printMessage( S_COLOR_YELLOW + "/position recall" + S_COLOR_WHITE + " - rewind your run and retry from any point." + "\n" );
        client.printMessage( S_COLOR_WHITE + "- While you RACE (not in practicemode) the server quietly snapshots your position, speed and" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  weapons twice a second. Afterwards, in practicemode, you can step back through those snapshots" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  and restart the run from any one of them - so you can drill the jump you keep missing without" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  running the map from the start every time." + "\n" );
        client.printMessage( S_COLOR_WHITE + "- The usual loop: race until you mess up, " + S_COLOR_YELLOW + "/practicemode" + S_COLOR_WHITE + ", " + S_COLOR_YELLOW + "/noclip" + S_COLOR_WHITE + ", then hold " + S_COLOR_YELLOW + "attack" + S_COLOR_WHITE + " to enter recall." + "\n" );
        client.printMessage( S_COLOR_WHITE + "  Rewind to just before the mistake, then " + S_COLOR_YELLOW + "/kill" + S_COLOR_WHITE + " - you respawn right there with your speed, weapons" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  and race clock intact and can retry that section. Repeat as often as you like." + "\n" );
        client.printMessage( S_COLOR_YELLOW + "Controls in recall (noclip, practicemode):" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- " + S_COLOR_YELLOW + "attack" + S_COLOR_WHITE + ": enter recall / leave it again.  " + S_COLOR_YELLOW + "forward" + S_COLOR_WHITE + " and " + S_COLOR_YELLOW + "back" + S_COLOR_WHITE + ": step one snapshot." + "\n" );
        client.printMessage( S_COLOR_WHITE + "- " + S_COLOR_YELLOW + "left" + S_COLOR_WHITE + " and " + S_COLOR_YELLOW + "right" + S_COLOR_WHITE + ": jump five at a time." + "\n" );
        client.printMessage( S_COLOR_WHITE + "- The display shows which snapshot you are on, the run time, the checkpoint and your speed." + "\n" );
        client.printMessage( S_COLOR_YELLOW + "Commands:" + "\n" );
        client.printMessage( S_COLOR_YELLOW + "/position recall <offset>" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Steps <offset> snapshots through the run (negative goes back, e.g. -10). Enters recall if you" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  aren't in it yet, so this works without the noclip keys - handy to bind." + "\n" );
        client.printMessage( S_COLOR_YELLOW + "/position recall start" + S_COLOR_WHITE + " / " + S_COLOR_YELLOW + "end" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Jumps to the first / last snapshot of the run." + "\n" );
        client.printMessage( S_COLOR_YELLOW + "/position recall cpX" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Jumps to just after checkpoint X, e.g. /position recall cp2." + "\n" );
        client.printMessage( S_COLOR_YELLOW + "/position recall rl" + S_COLOR_WHITE + " / " + S_COLOR_YELLOW + "pg" + S_COLOR_WHITE + " / " + S_COLOR_YELLOW + "gl" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Jumps to the first snapshot where you were carrying that weapon (rocket, plasma, grenade)." + "\n" );
        client.printMessage( S_COLOR_YELLOW + "/position recall exit" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Leaves recall and puts you back where you were before you entered (same as pressing attack)." + "\n" );
        client.printMessage( S_COLOR_YELLOW + "/position recall best [player]" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Recalls your best run of this session instead of your last one. With a name, recalls THAT" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  player's best run - the easiest way to learn a route someone faster is using." + "\n" );
        client.printMessage( S_COLOR_YELLOW + "/position recall current <player>" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Same, but takes the run that player is in the middle of right now." + "\n" );
        client.printMessage( S_COLOR_YELLOW + "/position recall steal" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- While spectating someone, takes the run they are on. No name needed." + "\n" );
        client.printMessage( S_COLOR_YELLOW + "/position recall extend [on|off]" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- When on, retrying from a recalled spot records over the rest of the run, so the snapshots" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  follow your improved line instead of the old one. Off by default." + "\n" );
        client.printMessage( S_COLOR_YELLOW + "/position recall interval [n|auto]" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Milliseconds between snapshots (500 by default; lower = finer rewind, but the buffer holds" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  800 of them, so it covers less of the run). 'auto' spreads them evenly over your best time." + "\n" );
        client.printMessage( S_COLOR_WHITE + "  With no value it prints the current setting." + "\n" );
        client.printMessage( S_COLOR_YELLOW + "/position recall delay [n]" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Frames you stay frozen after respawning into a recalled spot (20 by default) so walljump and" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  dash timing is the same every retry. With no value it prints the current setting." + "\n" );
        client.printMessage( S_COLOR_YELLOW + "/position recall fake [time]" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Advanced: treats your hand-saved position (/position save) as if it came from a run at the" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  given time in milliseconds, so restarting from it starts the clock there." + "\n" );
    }
    else if ( command == "top" )
    {
        client.printMessage( S_COLOR_YELLOW + "/top <map>" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Shows a list of the top record times for the current map (or the given map) along with the names and time" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  difference compared to the number 1 time. To see all lists visit: " + race_toplists.string + "." + "\n" );
    }
    else if ( command == "demolist" || command == "demoget"
              || command == "racedemolist" || command == "racedemoget" )
    {
        client.printMessage( S_COLOR_YELLOW + "/racedemolist [start#]" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Lists the saved runs for the map you are on: one demo per player, their" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  personal best. Every entry is numbered." + "\n" );
        client.printMessage( S_COLOR_YELLOW + "/racedemoget <#>" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Downloads one of them by its number, so you can watch it back." + "\n" );
        client.printMessage( S_COLOR_YELLOW + "/demolist [start#] and /demoget <#>" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- The same pair for this server's OWN recordings: a whole session with everyone" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  on the server in it, rather than a single player's run." + "\n" );
        client.printMessage( S_COLOR_WHITE + "- A long list starts at the newest; pass a number to page back through it." + "\n" );
    }
    else if ( command == "maplist" )
    {
        client.printMessage( S_COLOR_YELLOW + "/maplist <* | pattern> [<page# | prev | next>]" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Shows a list of available maps. Use wildcard '*' to list all maps. Alternatively, specify a" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  pattern keyword for a list of maps containing the pattern as a partial match. The second" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  argument is optional and is used to browse multiple pages of results." + "\n" );
    }
    else if ( command == "callvote" && subcommand == "map" )
    {
        client.printMessage( S_COLOR_YELLOW + "/callvote map <mapname>" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Calls a vote for the specified map. You can use /maplist to search for a map." + "\n" );
    }
    else if ( command == "callvote" && subcommand == "randmap" )
    {
        client.printMessage( S_COLOR_YELLOW + "/callvote randmap <* | pattern>" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Calls a vote for a random map in the current mappool. Use wildcard '*' to match any map." + "\n" );
        client.printMessage( S_COLOR_WHITE + "  Alternatively, specify a pattern keyword for a map containing the pattern as a partial match." + "\n" );
    }
    else if ( command == "flag" )
    {
        client.printMessage( S_COLOR_YELLOW + "/flag <reason>" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Flags the map you're on for review by the moderators. Use it for a map that's broken," + "\n" );
        client.printMessage( S_COLOR_WHITE + "  unfinishable, offensive, or a duplicate. Reason is optional (e.g. broken, offensive," + "\n" );
        client.printMessage( S_COLOR_WHITE + "  wrong_name, duplicate). Your name is attached automatically. Moderators can pull a" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  bad map from the vote pool and cycle." + "\n" );
    }
    else if ( command == "duel" || command == "accept" || command == "decline" || command == "forfeit" )
    {
        client.printMessage( S_COLOR_YELLOW + "/duel <player>" + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Challenges another player on this server to a 1v1 on the map you are both on. The name is" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  matched on any part of it with colour codes ignored, so /duel tud finds tudduf." + "\n" );
        client.printMessage( S_COLOR_WHITE + "  They have 60 seconds to /accept or /decline. With no argument, /duel shows your score." + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Once it is on, every finish you record on this map counts: your fastest one is your time," + "\n" );
        client.printMessage( S_COLOR_WHITE + "  and whoever is faster leads. Practice runs and runs in the other direction do not count." + "\n" );
        client.printMessage( S_COLOR_WHITE + "- The duel ends when the map changes, when someone types /forfeit (which is a loss), or when" + "\n" );
        client.printMessage( S_COLOR_WHITE + "  one of you leaves and does not come back within five minutes. The faster time then wins," + "\n" );
        client.printMessage( S_COLOR_WHITE + "  and the result goes on both of your profiles at " + race_toplists.string + "." + "\n" );
        client.printMessage( S_COLOR_WHITE + "- Only the two of you ever see a duel's messages." + "\n" );
    }
    else
    {
        client.printMessage( S_COLOR_WHITE + "Command not found.\n");
    }

    return true;
}

bool Cmd_Rules( Client@ client, const String &cmdString, const String &argsString, int argc )
{
    RACE_ShowRules(client, 0);
    return true;
}

