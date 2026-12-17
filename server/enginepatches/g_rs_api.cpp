/*
 * racesow-docker: direct HTTP reporting of race finishes to the central
 * stats API, straight from the game module — no log-scraping sidecar.
 *
 * This file is copied into source/game/ of the DenMSC racemod_2.1 tree at
 * image build time (the game CMakeLists globs *.cpp) and exposed to the
 * hrace AngelScript gametype as RS_ApiReportRace(...) via a patch to
 * g_ascript.cpp (see patch-api-natives.py). It POSTs the same JSON the
 * stats collector sends to /api/ingest, so the web API is unchanged:
 *
 *   {"version":V,"map":M,"source":"racelog",
 *    "records":[{"name":N,"login":L,"time":T,"checkpoints":[...]}]}
 *
 * Design constraints:
 *  - The game frame must never block: requests are queued and a single
 *    background thread drains them with libcurl.
 *  - The ingest endpoint is idempotent, so fire-and-forget with bounded
 *    retries is safe; permanent (4xx) failures are dropped and logged.
 *  - Logging from the worker uses stderr (thread-safe; lands in the
 *    container log). Engine Com_Printf is not safe off the main thread.
 *  - The .so can be dlclose()d on gametype shutdown; a destructor stops
 *    and joins the worker so no thread outlives the library.
 */

#include <curl/curl.h>

#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include <sys/stat.h>

namespace {

enum RequestType {
	REQ_POST_REPORT,   // fire-and-forget race finish -> /api/ingest
	REQ_GET_TOPSCORES, // live top scores -> swapped into the local topscores file
	REQ_GET_GHOST,     // WR ghost trajectory -> parsed into memory (RS_ApiPollGhost)
	REQ_GET_BLOCKED,   // live map blocklist -> stored in memory (RS_ApiPollBlocked)
	REQ_GET_MOTD,      // live message of the day -> stored in memory (RS_ApiPollMotd)
	REQ_GET_ANNOUNCE,  // rotating in-game announcements -> stored in memory (RS_ApiPollAnnounce)
	REQ_GET_RANKS,      // live per-map global ranks -> stored in memory (RS_ApiPollRanks)
	REQ_GET_MAPWEAPONS, // per-map weapon inventory -> stored in memory (RS_ApiPollMapWeapons)
	REQ_GET_LASTMAPS,   // recently-played maps -> stored in memory (RS_ApiPollLastMaps)
	REQ_GET_PLAYERREC,  // one player's PB on the current map -> stored per-slot (RS_ApiPollPlayerRecord)
	REQ_GET_MAPTOP,     // ANOTHER map's top board, asked for by one player -> per-slot (RS_ApiPollMapTop)
	REQ_GET_SAVEDSTART, // one player's saved start(s) on the current map -> per-slot (RS_ApiPollSavedStart)
	REQ_GET_AWARDS,     // one player's fresh "achievement unlocked" rows -> per-slot (RS_ApiPollAwards)
	REQ_GET_TOURNEY,    // current/next tournament + its map pool -> in memory (RS_ApiPollTourney)
	REQ_POST_TJOIN,     // tournament entry redeem -> per-slot REPLY body (RS_ApiPollTourneyJoin)
	REQ_POST_LOW        // player-triggered, repeatable, cheap-to-lose POSTs: saved start / clear
	                    // start, map flag. Never spooled; first POST evicted when the queue is full.
};

// note: no default member initializers — the game module builds as C++11,
// where they would make this a non-aggregate and break brace-initialization
struct ApiRequest {
	std::string url;
	std::string token;
	std::string body;
	int attempts;
	int type;             // RequestType
	std::string filePath; // REQ_GET_TOPSCORES: where the payload lands
	unsigned gen;         // REQ_GET_TOPSCORES / REQ_GET_PLAYERREC: fetch generation (stale = discard)
	int slot;             // REQ_GET_PLAYERREC: which player slot this result belongs to (else 0/unused)
};

constexpr size_t QUEUE_MAX = 256;
// Fetches only: they are fully reproducible on the next refresh interval, so
// burning retries on them is pointless. POST reports are never attempt-capped
// — a report is delivered, or it lands in the on-disk spool (see below).
constexpr int MAX_ATTEMPTS = 3;

// All mutable state lives on the heap behind a raw pointer, NOT in static
// objects. Static C++ objects get their destructors run from the __cxa_atexit
// list BEFORE this translation unit's __attribute__((destructor)) fires (both
// at process exit and, depending on glibc, at dlclose) — with a static
// std::thread that means ~thread() on a still-joinable worker, i.e.
// std::terminate on every clean shutdown. The struct is deliberately never
// freed: after rsApiShutdown joins the worker it is dead weight, and freeing
// it would just reopen the ordering race.
struct ApiState {
	std::mutex mutex;
	std::condition_variable cv;
	std::deque<ApiRequest> queue;
	std::thread worker;
	std::atomic<bool> stop;

	// Top-scores fetch handshake with the script thread. fetchGen is bumped
	// by every RS_ApiFetchTop; a completing request whose gen no longer
	// matches is discarded (the map changed / a newer fetch superseded it).
	// fetchResult is read-and-cleared by RS_ApiPollTop: 0 = nothing new,
	// 1 = fresh payload swapped into the file, -1 = fetch failed for good.
	std::atomic<unsigned> fetchGen;
	std::atomic<int> fetchResult;

	// WR-ghost fetch handshake (same shape as the top-scores one, separate so a
	// ghost fetch and a top-scores fetch never clobber each other's result).
	// The parsed trajectory lives here behind ghostMutex; the script thread
	// copies it out after RS_ApiPollGhost reports 1.
	std::atomic<unsigned> fetchGhostGen;
	std::atomic<int> fetchGhostResult;
	std::mutex ghostMutex;
	std::vector<int> ghostFrames; // flat: 9 ints per frame (x y z p yaw r vx vy vz)
	int ghostFrameCount;
	int ghostHz;
	int ghostTime;
	std::string ghostName; // record holder (raw, may carry ^ colour codes)
	std::string ghostCps;  // checkpoint frame indices, space-separated

	// Blocked-maps fetch handshake (same shape as the top-scores/ghost ones, a
	// separate result so a blocklist fetch never clobbers another fetch's
	// outcome). blockedText holds the raw payload (one lowercased map name per
	// line, possibly empty); the script thread copies it out with
	// RS_BlockedListText after RS_ApiPollBlocked reports 1.
	std::atomic<unsigned> fetchBlockedGen;
	std::atomic<int> fetchBlockedResult;
	std::mutex blockedMutex;
	std::string blockedText;

	// MOTD fetch handshake (same shape again). motdRaw holds the raw payload
	// INCLUDING its "RSMOTD\n" header line: empty therefore means "never
	// fetched", while a bare header means "fetched, admin wants no MOTD" — the
	// distinction keeps a cleared MOTD from being confused with a failure. The
	// worker only signals 1 when the payload actually changed, so the gametype
	// does not rewrite sv_MOTDString every refresh interval. The script thread
	// reads the header-stripped text with RS_MotdText after a poll of 1.
	std::atomic<unsigned> fetchMotdGen;
	std::atomic<int> fetchMotdResult;
	std::mutex motdMutex;
	std::string motdRaw;

	// Announcements fetch handshake (same shape as MOTD). announceRaw holds the
	// raw payload INCLUDING its "RSANN\n" header line: one message per following
	// line, which the gametype rotates through and broadcasts to everyone at a
	// low frequency. Empty = never fetched; a bare header = fetched but no
	// messages configured. Deduped on change so the gametype only re-parses the
	// list when an admin actually edits it. The script thread reads the
	// header-stripped text with RS_AnnounceText after RS_ApiPollAnnounce reports 1.
	std::atomic<unsigned> fetchAnnounceGen;
	std::atomic<int> fetchAnnounceResult;
	std::mutex announceMutex;
	std::string announceRaw;

	// Ranks fetch handshake (same shape as the blocked/motd ones). ranksText
	// holds the raw payload ("//ranks <total>\n<rank> <name>\n..."); the script
	// thread copies it out with RS_RanksText after RS_ApiPollRanks reports 1.
	// Deduped on change like MOTD so the gametype only re-parses the (possibly
	// large) blob when the ranks actually moved.
	std::atomic<unsigned> fetchRanksGen;
	std::atomic<int> fetchRanksResult;
	std::mutex ranksMutex;
	std::string ranksText;

	// Map-weapons fetch handshake (same shape as the blocked/ranks ones).
	// mapWeaponsText holds the raw payload (one "<map> code code ..." line per
	// map, a bare name = strafe); the script thread copies it out with
	// RS_MapWeaponsText after RS_ApiPollMapWeapons reports 1. Deduped on change
	// like MOTD/ranks so the gametype only re-parses the (large, but static)
	// table when it actually changed.
	std::atomic<unsigned> fetchMapWeaponsGen;
	std::atomic<int> fetchMapWeaponsResult;
	std::mutex mapWeaponsMutex;
	std::string mapWeaponsText;

	// Last-maps fetch handshake (same shape as the blocked/mapweapons ones).
	// lastMapsText holds the raw payload (one lowercased map name per line,
	// most-recent first); the script thread copies it out with RS_LastMapsText
	// after RS_ApiPollLastMaps reports 1. Deduped on change like the others so the
	// gametype only re-parses when the list actually moved.
	std::atomic<unsigned> fetchLastMapsGen;
	std::atomic<int> fetchLastMapsResult;
	std::mutex lastMapsMutex;
	std::string lastMapsText;

	// Per-player PB fetch handshake. Unlike every fetch above (one shared slot per
	// map), this is PER PLAYER: a player-record fetch is keyed by playerNum so
	// several joining players can be in flight at once without clobbering each
	// other. Fixed C array (std::atomic is not copyable, so a std::vector is
	// illegal); sized to a compile-time cap >= the engine's MAX_CLIENTS, matching
	// RS_MAX_BOT_SLOTS. playerRecText[i] holds the raw "//playerrec ..." payload
	// for slot i, guarded by the single playerRecMutex; the per-slot gen supersedes
	// an in-flight fetch (a re-join / rename on the same slot), and the per-slot
	// result is read-and-cleared by RS_ApiPollPlayerRecord(i).
	static const int RS_PLAYERREC_MAX = 256;
	std::atomic<unsigned> fetchPlayerRecGen[RS_PLAYERREC_MAX];
	std::atomic<int> fetchPlayerRecResult[RS_PLAYERREC_MAX];
	std::mutex playerRecMutex;
	std::string playerRecText[RS_PLAYERREC_MAX];

	// Per-player "/top <map>" fetch handshake — the same PER-PLAYER shape as the
	// player-record slots above, and for the same reason: two players can ask
	// about two different maps at once, so the payload cannot live in one shared
	// slot. Keyed by playerNum, guarded by mapTopMutex, superseded by a per-slot
	// gen, result read-and-cleared by RS_ApiPollMapTop(i).
	//
	// Deliberately NOT the REQ_GET_TOPSCORES path: that one is the CURRENT map's
	// board, it lands in a file the gametype's normal loader re-reads, and its
	// single shared fetchGen/fetchResult also drives the pending-record announce
	// verification. Routing an arbitrary map's board through it would let one
	// player's "/top othermap" satisfy a record announcement about the map
	// everyone is actually racing. This payload never touches a file at all.
	std::atomic<unsigned> fetchMapTopGen[RS_PLAYERREC_MAX];
	std::atomic<int> fetchMapTopResult[RS_PLAYERREC_MAX];
	std::mutex mapTopMutex;
	std::string mapTopText[RS_PLAYERREC_MAX];

	// Per-player saved-START fetch handshake — identical PER-PLAYER shape to the
	// player-record slots above (keyed by playerNum, one payload per slot behind
	// savedStartMutex, a per-slot gen to supersede an in-flight re-join fetch,
	// per-slot result read-and-cleared by RS_ApiPollSavedStart(i)). Shares the
	// RS_PLAYERREC_MAX cap (both are keyed by the same player slot).
	std::atomic<unsigned> fetchSavedStartGen[RS_PLAYERREC_MAX];
	std::atomic<int> fetchSavedStartResult[RS_PLAYERREC_MAX];
	std::mutex savedStartMutex;
	std::string savedStartText[RS_PLAYERREC_MAX];

	// Per-player "achievement unlocked" fetch handshake — identical PER-PLAYER
	// shape again (keyed by playerNum, payload per slot behind awardsMutex, a
	// per-slot gen to supersede an in-flight re-join fetch, per-slot result
	// read-and-cleared by RS_ApiPollAwards(i)). Shares the RS_PLAYERREC_MAX cap.
	std::atomic<unsigned> fetchAwardsGen[RS_PLAYERREC_MAX];
	std::atomic<int> fetchAwardsResult[RS_PLAYERREC_MAX];
	std::mutex awardsMutex;
	std::string awardsText[RS_PLAYERREC_MAX];

	// Tournament feed handshake (shared, one payload per server — same shape as
	// the lastmaps/mapweapons fetches). tourneyText holds the raw "RSTOURNEY"
	// payload INCLUDING its header line: empty means "never fetched", a bare
	// header means "fetched, nothing scheduled". Deduped on change so the
	// gametype only re-parses when the calendar actually moved.
	std::atomic<unsigned> fetchTourneyGen;
	std::atomic<int> fetchTourneyResult;
	std::mutex tourneyMutex;
	std::string tourneyText;

	// Tournament-join handshake. This is the only PER-SLOT POST: the reply body
	// is the whole point (the player has to be told whether their code worked),
	// so unlike every other POST it is not fire-and-forget and its response is
	// captured per player slot exactly like the awards/saved-start GETs.
	// Never retried and never spooled: a stale "you are registered" printed
	// minutes later to whoever now occupies the slot would be worse than
	// nothing, and the player can simply type the command again.
	std::atomic<unsigned> fetchTJoinGen[RS_PLAYERREC_MAX];
	std::atomic<int> fetchTJoinResult[RS_PLAYERREC_MAX];
	std::mutex tjoinMutex;
	std::string tjoinText[RS_PLAYERREC_MAX];

	ApiState()
		: stop( false ), fetchGen( 0 ), fetchResult( 0 ), fetchGhostGen( 0 ), fetchGhostResult( 0 ),
		  ghostFrameCount( 0 ), ghostHz( 0 ), ghostTime( 0 ),
		  fetchBlockedGen( 0 ), fetchBlockedResult( 0 ), fetchMotdGen( 0 ), fetchMotdResult( 0 ),
		  fetchAnnounceGen( 0 ), fetchAnnounceResult( 0 ),
		  fetchRanksGen( 0 ), fetchRanksResult( 0 ),
		  fetchMapWeaponsGen( 0 ), fetchMapWeaponsResult( 0 ),
		  fetchLastMapsGen( 0 ), fetchLastMapsResult( 0 ),
		  fetchTourneyGen( 0 ), fetchTourneyResult( 0 )
	{
		// Atomics can't be aggregate-initialized in the member-init list loop-free,
		// so zero the per-slot arrays here in the ctor body.
		for( int i = 0; i < RS_PLAYERREC_MAX; i++ ) {
			fetchPlayerRecGen[i].store( 0 );
			fetchPlayerRecResult[i].store( 0 );
			fetchMapTopGen[i].store( 0 );
			fetchMapTopResult[i].store( 0 );
			fetchSavedStartGen[i].store( 0 );
			fetchSavedStartResult[i].store( 0 );
			fetchAwardsGen[i].store( 0 );
			fetchAwardsResult[i].store( 0 );
			fetchTJoinGen[i].store( 0 );
			fetchTJoinResult[i].store( 0 );
		}
	}
};

// Script-thread-only accumulator for building a ghost upload body incrementally
// (RS_GhostBegin/Frame/End) — avoids an O(n^2) string concat in AngelScript.
std::string g_ghostBuild;
bool g_ghostBuildFirst = true;

ApiState *g_state = nullptr;

// Swallow the response body; we only care about the status code.
size_t discardBody( void *, size_t size, size_t nmemb, void * )
{
	return size * nmemb;
}

// Collect a (bounded) response body into a std::string.
constexpr size_t BODY_MAX = 1u << 20; // a top-50 payload is a few KB
size_t collectBody( void *data, size_t size, size_t nmemb, void *userp )
{
	std::string *out = (std::string *)userp;
	size_t n = size * nmemb;
	if( out->size() + n > BODY_MAX )
		return 0; // absurd payload; abort the transfer
	out->append( (const char *)data, n );
	return n;
}

// RFC3986 percent-encode for a query-string value. Player nicks need it (spaces,
// '&', '#', UTF-8 bytes would all corrupt "?map=..&name=<nick>"), and so do map
// names: the pool really does contain gu3#5-stickupkids, whose unencoded '#'
// turns the rest of the URL into a fragment the server never sees. curl does NOT
// auto-encode CURLOPT_URL. Hand-rolled + ASCII so it survives the POSIX-locale
// build; encodes everything except the RFC3986 unreserved set.
std::string urlEncode( const std::string &s )
{
	static const char hex[] = "0123456789ABCDEF";
	std::string out;
	out.reserve( s.size() );
	for( size_t i = 0; i < s.size(); i++ ) {
		unsigned char c = (unsigned char)s[i];
		if( ( c >= 'A' && c <= 'Z' ) || ( c >= 'a' && c <= 'z' ) ||
			( c >= '0' && c <= '9' ) || c == '-' || c == '_' || c == '.' || c == '~' ) {
			out.push_back( (char)c );
		} else {
			out.push_back( '%' );
			out.push_back( hex[c >> 4] );
			out.push_back( hex[c & 0xF] );
		}
	}
	return out;
}

// Longest map name we accept. The longest real one is 47 characters and the
// reverse boards ask for "<name>-reversed" (+9), so this is headroom.
static const size_t RS_MAP_NAME_MAX = 64;

// Punctuation a map name may contain after its first character. The twin of
// isSafeMapName in web/mapname.js (the stats API); keep the two in step.
//
// The rule used to stop at "_.-", which refused every fetch for the 22 real maps
// whose names carry a '!', '#', '^' or '`' - un-dead!020_3, gu3#5-stickupkids,
// 4^3, 3ont-p900`archi and friends. Their finishes were still reported and
// stored (the report path never had this guard), so those maps had a full
// leaderboard on the web and an empty `top` in game.
//
// It stays an allowlist rather than "anything printable" because the name is
// spliced into a console command ("map <name>"), a cfg line, a shell variable in
// entrypoint.sh/crashguard.sh, a file name under topscores/race/, and the
// double-quoted token format of the payload itself. So ';', '$', '&', quotes,
// the directory separators, '%' and the glob characters stay out for good. What
// is left is inert in all of those, and every caller percent-encodes the name
// into the query string on top of that.
static const char RS_MAP_NAME_PUNCT[] = "_.-!#^`~+=@()[],";

// Is this map name safe to put in a URL and to use as a file name?
bool rsMapNameOk( const char *mapname )
{
	if( !mapname || !mapname[0] )
		return false;
	// A leading '.' or '-' is what turns a name into "../.." or into something a
	// command line reads as an option: the first character is always alphanumeric.
	char first = mapname[0];
	if( !( ( first >= 'a' && first <= 'z' ) || ( first >= '0' && first <= '9' ) ) )
		return false;

	size_t n = 0;
	for( const char *p = mapname; *p; p++, n++ ) {
		if( n >= RS_MAP_NAME_MAX )
			return false;
		char c = *p;
		if( ( c >= 'a' && c <= 'z' ) || ( c >= '0' && c <= '9' ) )
			continue;
		if( strchr( RS_MAP_NAME_PUNCT, c ) == NULL )
			return false;
		if( c == '.' && p[1] == '.' )
			return false; // belt and braces: no directory escape
	}
	return true;
}

// -1 = transport error (retryable), otherwise the HTTP status.
long doGet( const ApiRequest &req, std::string &out )
{
	CURL *curl = curl_easy_init();
	if( !curl )
		return -1;

	struct curl_slist *headers = nullptr;
	if( !req.token.empty() ) {
		std::string auth = "Authorization: Bearer " + req.token;
		headers = curl_slist_append( headers, auth.c_str() );
	}

	curl_easy_setopt( curl, CURLOPT_URL, req.url.c_str() );
	if( headers )
		curl_easy_setopt( curl, CURLOPT_HTTPHEADER, headers );
	curl_easy_setopt( curl, CURLOPT_HTTPGET, 1L );
	curl_easy_setopt( curl, CURLOPT_CONNECTTIMEOUT, 5L );
	curl_easy_setopt( curl, CURLOPT_TIMEOUT, 10L );
	curl_easy_setopt( curl, CURLOPT_NOSIGNAL, 1L );
	curl_easy_setopt( curl, CURLOPT_FOLLOWLOCATION, 1L );
	curl_easy_setopt( curl, CURLOPT_MAXREDIRS, 3L );
	// http(s) only on redirects: never follow into file:// etc., and keep the
	// Authorization header from wandering to arbitrary protocols. NB: the
	// non-_STR option is the ONLY spelling libcurl 7.58 (the Ubuntu 18.04 build
	// target) has, so it must stay for the engine image — do not delete this
	// branch. curl 7.85+ deprecates it and warns, which is what CI builds the
	// e2e harness against; both spellings mean exactly the same thing.
#if defined( LIBCURL_VERSION_NUM ) && LIBCURL_VERSION_NUM >= 0x075500 /* 7.85.0 */
	curl_easy_setopt( curl, CURLOPT_REDIR_PROTOCOLS_STR, "http,https" );
#else
	curl_easy_setopt( curl, CURLOPT_REDIR_PROTOCOLS, (long)( CURLPROTO_HTTP | CURLPROTO_HTTPS ) );
#endif
	curl_easy_setopt( curl, CURLOPT_WRITEFUNCTION, collectBody );
	curl_easy_setopt( curl, CURLOPT_WRITEDATA, &out );

	CURLcode rc = curl_easy_perform( curl );
	long status = -1;
	if( rc == CURLE_OK )
		curl_easy_getinfo( curl, CURLINFO_RESPONSE_CODE, &status );
	else
		fprintf( stderr, "rs_api: %s: %s\n", req.url.c_str(), curl_easy_strerror( rc ) );

	if( headers )
		curl_slist_free_all( headers );
	curl_easy_cleanup( curl );
	return status;
}

// Read a file fully (worker thread; plain libc). Empty string when absent.
std::string readFileAll( const std::string &path )
{
	std::string out;
	FILE *f = fopen( path.c_str(), "rb" );
	if( !f )
		return out;
	char buf[8192];
	size_t n;
	while( ( n = fread( buf, 1, sizeof( buf ), f ) ) > 0 ) {
		out.append( buf, n );
		if( out.size() > BODY_MAX )
			break;
	}
	fclose( f );
	return out;
}

// tmp + rename so the engine (or a reader like the collector) never sees a
// half-written topscores file. Runs on the worker thread — plain libc only.
bool writeFileAtomic( const std::string &path, const std::string &data )
{
	std::string tmp = path + ".apitmp";
	FILE *f = fopen( tmp.c_str(), "wb" );
	if( !f )
		return false;
	size_t w = fwrite( data.data(), 1, data.size(), f );
	int rc = fclose( f );
	if( w != data.size() || rc != 0 ) {
		remove( tmp.c_str() );
		return false;
	}
	if( rename( tmp.c_str(), path.c_str() ) != 0 ) {
		remove( tmp.c_str() );
		return false;
	}
	return true;
}

// ---- undeliverable-report spool ---------------------------------------------
// A report the worker cannot deliver (shutdown drain against a dead API, or
// queue overflow) is appended here — one "<url>\t<body>" line — and re-queued
// on the next boot, so a web outage or a deploy can no longer permanently lose
// finishes. Bodies are single-line JSON (jsonEscapeInto escapes control chars)
// so the line framing is safe. Lives in the racelog bind mount next to
// events.log, which already persists across container rebuilds.
constexpr size_t SPOOL_LINE_MAX = 256 * 1024; // skips multi-MB ghost uploads
constexpr size_t SPOOL_LOAD_MAX = 128;        // per boot; keeps QUEUE_MAX headroom

std::string spoolPath()
{
	const char *base = getenv( "WARSOW_DIR" );
	if( !base || !base[0] )
		base = "/warsow";
	const char *fsgame = getenv( "FS_GAME" );
	if( !fsgame || !fsgame[0] )
		fsgame = "racemod";
	return std::string( base ) + "/" + fsgame + "/racelog/pending-reports.log";
}

// Append one undeliverable report (worker or script thread; O_APPEND keeps
// concurrent line appends whole at these sizes).
//
// The TYPE check is not redundant with the empty-body check: REQ_POST_TJOIN is
// the first non-report POST that carries a body, and spooling it would replay a
// tournament sign-up on the NEXT BOOT as if it were a race report (re-queued as
// a REQ_POST_REPORT to the join URL, with no player slot to answer to). A join
// is a live, repeatable player action; the right answer to a dropped one is for
// the player to type the command again, never for the server to remember it
// across a restart.
//
// REQ_POST_LOW is refused for the same reason (a player can generate them at
// will, and spooling them would let one player fill the spool and push other
// players' finishes out of it): a low-priority POST lost at queue overflow or
// at shutdown is acceptable, the player simply repeats the command.
//
// Callers select a REQ_POST_REPORT before calling (makeRoomLocked's ladder, and
// the shutdown drain's report branch), so the guard should never fire — it is
// the backstop that made the old queue-full path merely lose a tournament join
// instead of replaying one, and it stays for the next caller who forgets.
void spoolReport( const ApiRequest &req )
{
	if( req.type != REQ_POST_REPORT )
		return;
	if( req.url.empty() || req.body.empty() )
		return;
	if( req.url.size() + req.body.size() + 2 > SPOOL_LINE_MAX ) {
		fprintf( stderr, "rs_api: not spooling oversized report (%zu bytes)\n", req.body.size() );
		return;
	}
	FILE *f = fopen( spoolPath().c_str(), "ab" );
	if( !f ) {
		fprintf( stderr, "rs_api: cannot open report spool %s — report lost\n", spoolPath().c_str() );
		return;
	}
	fprintf( f, "%s\t%s\n", req.url.c_str(), req.body.c_str() );
	fclose( f );
	fprintf( stderr, "rs_api: spooled undeliverable report for redelivery next boot\n" );
}

// Load the spool left by a previous run. The auth token is NOT persisted to
// disk; redelivery uses the container's INGEST_TOKEN env, which is the same
// secret the gametype passes on live reports.
//
// At most SPOOL_LOAD_MAX lines are loaded per boot, and a line that was not
// loaded is NEVER destroyed: it is written back to the spool for the next boot.
// (This used to remove() the whole file after the first 128 lines, silently
// destroying the rest.) Race finishes are preferred: a finish line is one whose
// body contains "records":[ - only RS_ApiReportRace emits that - and all of them
// are picked before any other report line, so a pile of junk ahead of a finish
// cannot crowd it out of the budget. The returned vector is in original file
// order among the picked lines.
//
// Lines left on disk are re-tried on the NEXT boot only (same cadence as
// before); nothing re-reads the spool while the server runs.
//
// Only the bytes present when the file was opened (fstat size) are considered,
// and only '\n'-terminated lines: a partial last line belongs to a concurrent
// writer (makeRoomLocked appends on the game thread) and is preserved. The
// rewrite goes to <spool>.tmp first; then, under s->mutex when s is given (the
// appender holds the same mutex), whatever was appended after `consumed` is
// copied onto the temp file and it is renamed over the spool. Any failure
// leaves the original spool untouched and returns nothing (not delivered this
// boot, nothing lost, nothing duplicated).
std::vector<ApiRequest> loadSpool( ApiState *s = nullptr )
{
	std::vector<ApiRequest> out;
	std::string path = spoolPath();
	FILE *f = fopen( path.c_str(), "rb" );
	if( !f )
		return out;
	struct stat st;
	if( fstat( fileno( f ), &st ) != 0 ) {
		fprintf( stderr, "rs_api: cannot stat report spool %s - leaving it alone\n", path.c_str() );
		fclose( f );
		return out;
	}
	const size_t limit = (size_t)st.st_size;

	struct SpoolLine {
		std::string line;
		bool finish;
		bool picked;
	};
	std::vector<SpoolLine> lines;
	std::string line;
	size_t skipped = 0;
	size_t consumed = 0; // offset just past the last '\n' within `limit`
	size_t pos = 0;
	int c;
	while( pos < limit && ( c = fgetc( f ) ) != EOF ) {
		pos++;
		if( c != '\n' ) {
			if( line.size() < SPOOL_LINE_MAX )
				line += (char)c; // oversized lines saturate and are rejected below
			continue;
		}
		consumed = pos;
		size_t tab = line.find( '\t' );
		if( tab != std::string::npos && tab > 0 && tab + 1 < line.size() &&
			line.size() < SPOOL_LINE_MAX ) {
			SpoolLine sl;
			sl.line = line;
			sl.finish = line.find( "\"records\":[", tab + 1 ) != std::string::npos;
			sl.picked = false;
			lines.push_back( std::move( sl ) );
		} else if( !line.empty() ) {
			skipped++;
		}
		line.clear();
	}
	fclose( f );

	// Nothing complete in the file (e.g. only a partial line from a writer in
	// flight): leave it exactly as it is.
	if( consumed == 0 )
		return out;

	size_t picked = 0;
	for( size_t i = 0; i < lines.size() && picked < SPOOL_LOAD_MAX; i++ )
		if( lines[i].finish ) {
			lines[i].picked = true;
			picked++;
		}
	for( size_t i = 0; i < lines.size() && picked < SPOOL_LOAD_MAX; i++ )
		if( !lines[i].picked ) {
			lines[i].picked = true;
			picked++;
		}

	// Write back everything not picked.
	std::string tmp = path + ".tmp";
	bool ok = true;
	size_t left = 0;
	FILE *t = fopen( tmp.c_str(), "wb" );
	if( !t ) {
		ok = false;
	} else {
		for( size_t i = 0; i < lines.size() && ok; i++ ) {
			if( lines[i].picked )
				continue;
			if( fwrite( lines[i].line.data(), 1, lines[i].line.size(), t ) != lines[i].line.size() ||
				fputc( '\n', t ) == EOF )
				ok = false;
			else
				left++;
		}
		if( fclose( t ) != 0 )
			ok = false;
	}
	if( !ok ) {
		fprintf( stderr, "rs_api: cannot write %s - leaving the report spool for the next boot\n", tmp.c_str() );
		remove( tmp.c_str() );
		return std::vector<ApiRequest>();
	}

	// Swap: append what the game thread added since we read, then rename.
	{
		std::unique_lock<std::mutex> lock;
		if( s )
			lock = std::unique_lock<std::mutex>( s->mutex );
		bool swapped = true;
		FILE *cur = fopen( path.c_str(), "rb" );
		if( !cur ) {
			// The spool vanished under us: nothing to preserve beyond the temp.
			swapped = ( left == 0 ) ? true : ( rename( tmp.c_str(), path.c_str() ) == 0 );
			if( left == 0 )
				remove( tmp.c_str() );
		} else {
			FILE *app = fopen( tmp.c_str(), "ab" );
			if( !app || fseek( cur, (long)consumed, SEEK_SET ) != 0 ) {
				swapped = false;
			} else {
				char buf[8192];
				size_t n;
				while( swapped && ( n = fread( buf, 1, sizeof( buf ), cur ) ) > 0 )
					if( fwrite( buf, 1, n, app ) != n )
						swapped = false;
				if( ferror( cur ) )
					swapped = false;
			}
			if( app && fclose( app ) != 0 )
				swapped = false;
			fclose( cur );
			if( swapped ) {
				struct stat ts;
				if( stat( tmp.c_str(), &ts ) != 0 ) {
					swapped = false;
				} else if( ts.st_size == 0 ) {
					remove( tmp.c_str() );
					remove( path.c_str() );
				} else if( rename( tmp.c_str(), path.c_str() ) != 0 ) {
					swapped = false;
				}
			}
		}
		if( !swapped ) {
			fprintf( stderr, "rs_api: cannot replace report spool %s - leaving it for the next boot\n", path.c_str() );
			remove( tmp.c_str() );
			return std::vector<ApiRequest>();
		}
	}

	const char *token = getenv( "INGEST_TOKEN" );
	for( size_t i = 0; i < lines.size(); i++ ) {
		if( !lines[i].picked )
			continue;
		size_t tab = lines[i].line.find( '\t' );
		out.push_back( ApiRequest{ lines[i].line.substr( 0, tab ), token ? token : "",
			lines[i].line.substr( tab + 1 ), 0, REQ_POST_REPORT, "", 0, 0 } );
	}
	if( !out.empty() || skipped || left )
		fprintf( stderr, "rs_api: re-queued %zu spooled report(s), skipped %zu, %zu left on disk for the next boot\n",
			out.size(), skipped, left );
	return out;
}

// Make room for one more request when the queue is at QUEUE_MAX. Caller holds
// s->mutex.
//
// The eviction order is a strict preference ladder over what a dropped request
// actually costs:
//
//  1. Any FETCH. Every fetch — top scores, ghost, blocklist, MOTD, ranks,
//     map weapons, last maps, per-player record / saved start / awards,
//     tournament — is reissued on its own refresh interval or on the next
//     join, so losing one costs at most that interval. This is why the test is
//     "not a POST" rather than a list of GET types: this used to be thirteen
//     hand-maintained allowlists, one per RS_ApiFetch* entry point, each
//     naming only the types that existed when it was written. RS_ApiFetchTop's
//     still named exactly two, so a queue holding a MOTD or ranks fetch looked
//     "all reports" to it and it spooled a finish instead of dropping a fetch
//     it could have reissued 30 seconds later.
//  2. The oldest REQ_POST_LOW (saved start / clear start, map flag), simply
//     dropped. Those are player-triggered and repeatable, so a player can spam
//     them at will; before this tier they shared REQ_POST_REPORT and a flood
//     of /savestart pushed other players' race finishes into the spool (and,
//     past the boot reload cap, out of existence). Never spooled.
//  3. The oldest REPORT, to the on-disk spool, where the next boot redelivers
//     it. A finish happens once, so it is never simply dropped.
//  4. Only if the queue is nothing but tournament joins: the oldest of those.
//     A join cannot be spooled (replaying a sign-up on the next boot would
//     answer a slot whose occupant has long since left — see ApiState) and its
//     player is waiting on the reply, so it outranks a report here and is
//     dropped only when there is no other candidate at all. The gametype times
//     a pending join out, and the player can type the command again.
//
// Note step 3 scans for a REPORT rather than taking queue.front(): the front
// could be a tournament join, which spoolReport() correctly refuses to write —
// so the old "spool the front, then pop it" pair silently discarded that join,
// exactly the outcome the ladder above exists to avoid.
void makeRoomLocked( ApiState *s )
{
	if( s->queue.size() < QUEUE_MAX )
		return;

	for( std::deque<ApiRequest>::iterator it = s->queue.begin(); it != s->queue.end(); ++it ) {
		if( it->type != REQ_POST_REPORT && it->type != REQ_POST_TJOIN && it->type != REQ_POST_LOW ) {
			s->queue.erase( it );
			return;
		}
	}

	for( std::deque<ApiRequest>::iterator it = s->queue.begin(); it != s->queue.end(); ++it ) {
		if( it->type == REQ_POST_LOW ) {
			// Rate-limited: a spammer would otherwise flood stderr too.
			static unsigned lowDrops = 0;
			if( lowDrops++ % 100 == 0 )
				fprintf( stderr, "rs_api: queue full, dropping a low-priority POST (saved start / flag)\n" );
			s->queue.erase( it );
			return;
		}
	}

	for( std::deque<ApiRequest>::iterator it = s->queue.begin(); it != s->queue.end(); ++it ) {
		if( it->type == REQ_POST_REPORT ) {
			fprintf( stderr, "rs_api: queue full, spooling oldest report\n" );
			spoolReport( *it );
			s->queue.erase( it );
			return;
		}
	}

	fprintf( stderr, "rs_api: queue full of tournament joins, dropping the oldest\n" );
	s->queue.pop_front();
}

// -1 = transport error (retryable), otherwise the HTTP status.
//
// `out` is normally null: a report POST throws its reply away. The tournament
// join is the one POST whose BODY is the payload (it answers with the lines to
// print to the player), so it passes a buffer and gets the response collected
// into it — same collectBody writer doGet uses.
long doPost( const ApiRequest &req, std::string *out = nullptr )
{
	CURL *curl = curl_easy_init();
	if( !curl )
		return -1;

	struct curl_slist *headers = nullptr;
	headers = curl_slist_append( headers, "Content-Type: application/json" );
	if( !req.token.empty() ) {
		std::string auth = "Authorization: Bearer " + req.token;
		headers = curl_slist_append( headers, auth.c_str() );
	}

	curl_easy_setopt( curl, CURLOPT_URL, req.url.c_str() );
	curl_easy_setopt( curl, CURLOPT_HTTPHEADER, headers );
	curl_easy_setopt( curl, CURLOPT_POSTFIELDS, req.body.c_str() );
	curl_easy_setopt( curl, CURLOPT_POSTFIELDSIZE, (long)req.body.size() );
	curl_easy_setopt( curl, CURLOPT_CONNECTTIMEOUT, 5L );
	curl_easy_setopt( curl, CURLOPT_TIMEOUT, 10L );
	curl_easy_setopt( curl, CURLOPT_NOSIGNAL, 1L ); // threads + SIGALRM don't mix
	curl_easy_setopt( curl, CURLOPT_FOLLOWLOCATION, 1L );
	curl_easy_setopt( curl, CURLOPT_MAXREDIRS, 3L );
	// Same restriction as the topscores fetch above: a redirect may only land on
	// http(s), never file:// / ftp:// / gopher://, with the bearer token attached.
#if defined( LIBCURL_VERSION_NUM ) && LIBCURL_VERSION_NUM >= 0x075500 /* 7.85.0 */
	curl_easy_setopt( curl, CURLOPT_REDIR_PROTOCOLS_STR, "http,https" );
#else
	curl_easy_setopt( curl, CURLOPT_REDIR_PROTOCOLS, (long)( CURLPROTO_HTTP | CURLPROTO_HTTPS ) );
#endif
	if( out ) {
		curl_easy_setopt( curl, CURLOPT_WRITEFUNCTION, collectBody );
		curl_easy_setopt( curl, CURLOPT_WRITEDATA, out );
	} else {
		curl_easy_setopt( curl, CURLOPT_WRITEFUNCTION, discardBody );
	}

	CURLcode rc = curl_easy_perform( curl );
	long status = -1;
	if( rc == CURLE_OK )
		curl_easy_getinfo( curl, CURLINFO_RESPONSE_CODE, &status );
	else
		fprintf( stderr, "rs_api: %s: %s\n", req.url.c_str(), curl_easy_strerror( rc ) );

	curl_slist_free_all( headers );
	curl_easy_cleanup( curl );
	return status;
}

// Parse the flat-text WR ghost payload the web serves at /api/game/ghost:
//   line 1: RSGHOST <v> <hz> <time> <frameCount>
//   line 2: <holder name>
//   line 3: <cp frame indices, space separated, maybe empty>
//   then <frameCount> lines of: x y z pitch yaw roll vx vy vz
// Positions are truncated to ints (a ghost path needs no sub-unit precision).
// Returns false on anything that is not a well-formed ghost (proxy error page,
// truncated body, etc.) so it can never drive a bot from garbage.
bool parseGhostPayload( const std::string &payload, std::vector<int> &frames,
	int &frameCount, int &hz, int &timeMs, std::string &name, std::string &cps )
{
	if( payload.compare( 0, 8, "RSGHOST " ) != 0 )
		return false;

	size_t pos = 0;
	std::string line;
	auto nextLine = [&]( std::string &out ) -> bool {
		if( pos > payload.size() )
			return false;
		size_t nl = payload.find( '\n', pos );
		if( nl == std::string::npos ) {
			out = payload.substr( pos );
			pos = payload.size() + 1;
		} else {
			out = payload.substr( pos, nl - pos );
			pos = nl + 1;
		}
		return true;
	};

	std::string header;
	if( !nextLine( header ) )
		return false;
	int v = 0;
	if( sscanf( header.c_str(), "RSGHOST %d %d %d %d", &v, &hz, &timeMs, &frameCount ) != 4 )
		return false;
	if( frameCount < 0 || frameCount > 200000 || hz <= 0 || hz > 1000 )
		return false;

	if( !nextLine( name ) )
		return false;
	if( !nextLine( cps ) )
		return false; // may be empty, but the line must exist

	frames.clear();
	frames.reserve( (size_t)frameCount * 9 );
	int got = 0;
	while( got < frameCount && nextLine( line ) ) {
		float f[9];
		if( sscanf( line.c_str(), "%f %f %f %f %f %f %f %f %f",
				&f[0], &f[1], &f[2], &f[3], &f[4], &f[5], &f[6], &f[7], &f[8] ) != 9 )
			break;
		// float->int of inf/NaN/out-of-range is UB — reject the frame line
		// (world coordinates and velocities fit comfortably inside +/-1e9).
		bool finite = true;
		for( int k = 0; k < 9; k++ ) {
			if( !std::isfinite( f[k] ) || f[k] < -1e9f || f[k] > 1e9f ) {
				finite = false;
				break;
			}
		}
		if( !finite )
			break;
		for( int k = 0; k < 9; k++ )
			frames.push_back( (int)f[k] );
		got++;
	}
	frameCount = got;
	return got >= 2;
}

void workerMain( ApiState *s )
{
	// Redeliver anything a previous run had to spool (deploy/outage overlap).
	{
		std::vector<ApiRequest> spooled = loadSpool( s );
		if( !spooled.empty() ) {
			std::lock_guard<std::mutex> lock( s->mutex );
			for( size_t i = 0; i < spooled.size(); i++ )
				s->queue.push_back( std::move( spooled[i] ) );
		}
	}

	// Once one drain attempt fails during shutdown, the API is presumed down
	// for the rest of the drain: every remaining report is spooled without a
	// network attempt, so a dead API costs ONE curl timeout instead of one per
	// queued report (which could blow the container's stop grace entirely).
	bool stopDrainFailed = false;

	for( ;; ) {
		ApiRequest req;
		{
			std::unique_lock<std::mutex> lock( s->mutex );
			s->cv.wait( lock, [s] { return s->stop.load() || !s->queue.empty(); } );
			if( s->queue.empty() )
				return; // stop requested and nothing left to send
			req = std::move( s->queue.front() );
			s->queue.pop_front();
		}

		long status;
		if( req.type == REQ_GET_GHOST ) {
			if( s->stop.load() )
				continue;
			std::string payload;
			status = doGet( req, payload );
			bool current = req.gen == s->fetchGhostGen.load();
			if( status >= 200 && status < 300 ) {
				if( !current )
					continue; // superseded (map changed / newer fetch) — drop
				std::vector<int> frames;
				int fc = 0, hz = 0, tm = 0;
				std::string nm, cps;
				if( parseGhostPayload( payload, frames, fc, hz, tm, nm, cps ) ) {
					std::lock_guard<std::mutex> lock( s->ghostMutex );
					s->ghostFrames.swap( frames );
					s->ghostFrameCount = fc;
					s->ghostHz = hz;
					s->ghostTime = tm;
					s->ghostName = nm;
					s->ghostCps = cps;
					s->fetchGhostResult.store( 1 );
				} else {
					fprintf( stderr, "rs_api: rejecting non-ghost payload from %s\n", req.url.c_str() );
					s->fetchGhostResult.store( -1 );
				}
				continue;
			}
			if( !current )
				continue;
			bool permanent = status >= 400 && status < 500;
			req.attempts++;
			if( permanent || req.attempts >= MAX_ATTEMPTS ) {
				// 404 = no WR ghost for this map yet — expected, not logged.
				if( status != 404 )
					fprintf( stderr, "rs_api: ghost fetch failed for good, status %ld: %s\n",
						status, req.url.c_str() );
				s->fetchGhostResult.store( -1 );
				continue;
			}
			// transient: fall through to the requeue below
		} else if( req.type == REQ_GET_TOPSCORES ) {
			// A fetch queued when shutdown is already under way is worthless:
			// nobody will ever poll the result.
			if( s->stop.load() )
				continue;

			std::string payload;
			status = doGet( req, payload );
			bool current = req.gen == s->fetchGen.load();
			if( status >= 200 && status < 300 ) {
				if( !current )
					continue; // superseded while in flight — drop silently
				// A topscores payload always starts with its "//<map> top
				// scores" header. Anything else (captive portal, proxy error
				// page answering 200) must never reach the records file —
				// the loader would tokenize garbage into 0ms "records".
				if( payload.compare( 0, 2, "//" ) != 0 ) {
					fprintf( stderr, "rs_api: rejecting non-topscores payload from %s\n",
						req.url.c_str() );
					s->fetchResult.store( -1 );
					continue;
				}
				// Unchanged since the last swap: skip the write AND the
				// poll signal — reloading an identical payload is pure
				// churn for the gametype's merge every interval.
				if( payload == readFileAll( req.filePath ) )
					continue;
				if( writeFileAtomic( req.filePath, payload ) ) {
					s->fetchResult.store( 1 );
				} else {
					fprintf( stderr, "rs_api: cannot write %s\n", req.filePath.c_str() );
					s->fetchResult.store( -1 );
				}
				continue;
			}
			if( !current )
				continue; // superseded — do not burn retries on a stale fetch
			bool permanent = status >= 400 && status < 500;
			req.attempts++;
			if( permanent || req.attempts >= MAX_ATTEMPTS ) {
				// 404 is the expected "no central records for this map yet" —
				// not worth a log line per refresh interval.
				if( status != 404 )
					fprintf( stderr, "rs_api: top-scores fetch failed for good, status %ld: %s\n",
						status, req.url.c_str() );
				s->fetchResult.store( -1 );
				continue;
			}
		} else if( req.type == REQ_GET_BLOCKED ) {
			// A fetch queued once shutdown is under way is worthless: nobody
			// will ever poll the result.
			if( s->stop.load() )
				continue;
			std::string payload;
			status = doGet( req, payload );
			bool current = req.gen == s->fetchBlockedGen.load();
			if( status >= 200 && status < 300 ) {
				if( !current )
					continue; // superseded while in flight — drop silently
				// The list is plain text, one map name per line; an empty body
				// is valid ("nothing blocked"). Reject an HTML body, though — a
				// captive portal / proxy error page answering 200 must never
				// overwrite the good list. Map names never contain '<', so its
				// presence marks a non-blocklist payload.
				if( payload.find( '<' ) != std::string::npos ) {
					fprintf( stderr, "rs_api: rejecting non-blocklist payload from %s\n",
						req.url.c_str() );
					s->fetchBlockedResult.store( -1 );
					continue;
				}
				{
					std::lock_guard<std::mutex> lock( s->blockedMutex );
					s->blockedText.swap( payload );
				}
				s->fetchBlockedResult.store( 1 );
				continue;
			}
			if( !current )
				continue; // superseded — do not burn retries on a stale fetch
			bool permanent = status >= 400 && status < 500;
			req.attempts++;
			if( permanent || req.attempts >= MAX_ATTEMPTS ) {
				if( status != 404 )
					fprintf( stderr, "rs_api: blocked-maps fetch failed for good, status %ld: %s\n",
						status, req.url.c_str() );
				s->fetchBlockedResult.store( -1 );
				continue;
			}
			// transient: fall through to the requeue below
		} else if( req.type == REQ_GET_MOTD ) {
			// A fetch queued once shutdown is under way is worthless: nobody
			// will ever poll the result.
			if( s->stop.load() )
				continue;
			std::string payload;
			status = doGet( req, payload );
			bool current = req.gen == s->fetchMotdGen.load();
			if( status >= 200 && status < 300 ) {
				if( !current )
					continue; // superseded while in flight — drop silently
				// The web always prefixes the text with an "RSMOTD" header
				// line, so a captive portal / proxy error page answering 200
				// can never become the message of the day.
				if( payload.compare( 0, 7, "RSMOTD\n" ) != 0 ) {
					fprintf( stderr, "rs_api: rejecting non-motd payload from %s\n",
						req.url.c_str() );
					s->fetchMotdResult.store( -1 );
					continue;
				}
				{
					std::lock_guard<std::mutex> lock( s->motdMutex );
					// Unchanged since the last swap: skip the signal — the
					// gametype would only rewrite sv_MOTDString with the same
					// value (same idea as the topscores file compare).
					if( payload == s->motdRaw )
						continue;
					s->motdRaw.swap( payload );
				}
				s->fetchMotdResult.store( 1 );
				continue;
			}
			if( !current )
				continue; // superseded — do not burn retries on a stale fetch
			bool permanent = status >= 400 && status < 500;
			req.attempts++;
			if( permanent || req.attempts >= MAX_ATTEMPTS ) {
				if( status != 404 )
					fprintf( stderr, "rs_api: motd fetch failed for good, status %ld: %s\n",
						status, req.url.c_str() );
				s->fetchMotdResult.store( -1 );
				continue;
			}
			// transient: fall through to the requeue below
		} else if( req.type == REQ_GET_ANNOUNCE ) {
			// A fetch queued once shutdown is under way is worthless: nobody
			// will ever poll the result.
			if( s->stop.load() )
				continue;
			std::string payload;
			status = doGet( req, payload );
			bool current = req.gen == s->fetchAnnounceGen.load();
			if( status >= 200 && status < 300 ) {
				if( !current )
					continue; // superseded while in flight — drop silently
				// The web always prefixes the list with an "RSANN" header line,
				// so a captive portal / proxy error page answering 200 can never
				// become the announcement rotation.
				if( payload.compare( 0, 6, "RSANN\n" ) != 0 ) {
					fprintf( stderr, "rs_api: rejecting non-announce payload from %s\n",
						req.url.c_str() );
					s->fetchAnnounceResult.store( -1 );
					continue;
				}
				{
					std::lock_guard<std::mutex> lock( s->announceMutex );
					// Unchanged since the last swap: skip the signal — the
					// gametype would only re-parse the same list (same idea as
					// the MOTD compare).
					if( payload == s->announceRaw )
						continue;
					s->announceRaw.swap( payload );
				}
				s->fetchAnnounceResult.store( 1 );
				continue;
			}
			if( !current )
				continue; // superseded — do not burn retries on a stale fetch
			bool permanent = status >= 400 && status < 500;
			req.attempts++;
			if( permanent || req.attempts >= MAX_ATTEMPTS ) {
				if( status != 404 )
					fprintf( stderr, "rs_api: announce fetch failed for good, status %ld: %s\n",
						status, req.url.c_str() );
				s->fetchAnnounceResult.store( -1 );
				continue;
			}
			// transient: fall through to the requeue below
		} else if( req.type == REQ_GET_RANKS ) {
			// A fetch queued once shutdown is under way is worthless: nobody
			// will ever poll the result.
			if( s->stop.load() )
				continue;
			std::string payload;
			status = doGet( req, payload );
			bool current = req.gen == s->fetchRanksGen.load();
			if( status >= 200 && status < 300 ) {
				if( !current )
					continue; // superseded while in flight - drop silently
				// The ranks payload always starts with its "//ranks" header;
				// reject anything else (captive portal / proxy error page
				// answering 200) so the gametype never parses garbage into
				// player ranks.
				if( payload.compare( 0, 2, "//" ) != 0 ) {
					fprintf( stderr, "rs_api: rejecting non-ranks payload from %s\n",
						req.url.c_str() );
					s->fetchRanksResult.store( -1 );
					continue;
				}
				{
					std::lock_guard<std::mutex> lock( s->ranksMutex );
					// Unchanged since the last swap: skip the signal so the
					// gametype doesn't re-parse an identical blob every
					// interval (same idea as the topscores/motd compare).
					if( payload == s->ranksText )
						continue;
					s->ranksText.swap( payload );
				}
				s->fetchRanksResult.store( 1 );
				continue;
			}
			if( !current )
				continue; // superseded - do not burn retries on a stale fetch
			bool permanent = status >= 400 && status < 500;
			req.attempts++;
			if( permanent || req.attempts >= MAX_ATTEMPTS ) {
				// 404 is the expected "no central records for this map yet".
				if( status != 404 )
					fprintf( stderr, "rs_api: ranks fetch failed for good, status %ld: %s\n",
						status, req.url.c_str() );
				s->fetchRanksResult.store( -1 );
				continue;
			}
			// transient: fall through to the requeue below
		} else if( req.type == REQ_GET_MAPWEAPONS ) {
			// A fetch queued once shutdown is under way is worthless: nobody
			// will ever poll the result.
			if( s->stop.load() )
				continue;
			std::string payload;
			status = doGet( req, payload );
			bool current = req.gen == s->fetchMapWeaponsGen.load();
			if( status >= 200 && status < 300 ) {
				if( !current )
					continue; // superseded while in flight - drop silently
				// Plain text, one "<map> code code ..." line per map; an empty
				// body is valid. Reject an HTML body, though - a captive portal
				// / proxy error page answering 200 must never overwrite the good
				// table. Map lines never contain '<'.
				if( payload.find( '<' ) != std::string::npos ) {
					fprintf( stderr, "rs_api: rejecting non-mapweapons payload from %s\n",
						req.url.c_str() );
					s->fetchMapWeaponsResult.store( -1 );
					continue;
				}
				{
					std::lock_guard<std::mutex> lock( s->mapWeaponsMutex );
					// Unchanged since the last swap: skip the signal so the
					// gametype doesn't re-parse the (large) table every interval
					// (same idea as the motd/ranks compare).
					if( payload == s->mapWeaponsText )
						continue;
					s->mapWeaponsText.swap( payload );
				}
				s->fetchMapWeaponsResult.store( 1 );
				continue;
			}
			if( !current )
				continue; // superseded - do not burn retries on a stale fetch
			bool permanent = status >= 400 && status < 500;
			req.attempts++;
			if( permanent || req.attempts >= MAX_ATTEMPTS ) {
				if( status != 404 )
					fprintf( stderr, "rs_api: map-weapons fetch failed for good, status %ld: %s\n",
						status, req.url.c_str() );
				s->fetchMapWeaponsResult.store( -1 );
				continue;
			}
			// transient: fall through to the requeue below
		} else if( req.type == REQ_GET_TOURNEY ) {
			// A fetch queued once shutdown is under way is worthless: nobody
			// will ever poll the result.
			if( s->stop.load() )
				continue;
			std::string payload;
			status = doGet( req, payload );
			bool current = req.gen == s->fetchTourneyGen.load();
			if( status >= 200 && status < 300 ) {
				if( !current )
					continue; // superseded while in flight - drop silently
				// The web always leads with an "RSTOURNEY" header; a bare header
				// is the real "nothing scheduled" state. Anything else is a
				// captive portal / proxy error page answering 200 and must never
				// replace the good payload.
				if( payload.compare( 0, 9, "RSTOURNEY" ) != 0 ) {
					fprintf( stderr, "rs_api: rejecting non-tournament payload from %s\n",
						req.url.c_str() );
					s->fetchTourneyResult.store( -1 );
					continue;
				}
				{
					std::lock_guard<std::mutex> lock( s->tourneyMutex );
					// Unchanged since the last swap: skip the signal so the
					// gametype doesn't re-parse an identical payload every
					// interval (same idea as the motd/ranks/lastmaps compare).
					if( payload == s->tourneyText )
						continue;
					s->tourneyText.swap( payload );
				}
				s->fetchTourneyResult.store( 1 );
				continue;
			}
			if( !current )
				continue; // superseded - do not burn retries on a stale fetch
			bool permanent = status >= 400 && status < 500;
			req.attempts++;
			if( permanent || req.attempts >= MAX_ATTEMPTS ) {
				if( status != 404 )
					fprintf( stderr, "rs_api: tournament fetch failed for good, status %ld: %s\n",
						status, req.url.c_str() );
				s->fetchTourneyResult.store( -1 );
				continue;
			}
			// transient: fall through to the requeue below
		} else if( req.type == REQ_POST_TJOIN ) {
			// The one POST whose REPLY matters: keyed by req.slot like the
			// per-player GETs, and NEVER retried or spooled — see the ApiState
			// comment. A failure just tells the player to try again.
			if( req.slot < 0 || req.slot >= ApiState::RS_PLAYERREC_MAX )
				continue;
			if( s->stop.load() )
				continue;
			std::string payload;
			status = doPost( req, &payload );
			if( req.gen != s->fetchTJoinGen[req.slot].load() )
				continue; // superseded (the slot's occupant re-issued or left)
			if( status >= 200 && status < 300 && payload.compare( 0, 7, "RSTJOIN" ) == 0 ) {
				{
					std::lock_guard<std::mutex> lock( s->tjoinMutex );
					s->tjoinText[req.slot].swap( payload );
				}
				s->fetchTJoinResult[req.slot].store( 1 );
				continue;
			}
			if( status != 200 )
				fprintf( stderr, "rs_api: tournament join failed, status %ld: %s\n",
					status, req.url.c_str() );
			s->fetchTJoinResult[req.slot].store( -1 );
			continue;
		} else if( req.type == REQ_GET_LASTMAPS ) {
			// A fetch queued once shutdown is under way is worthless: nobody
			// will ever poll the result.
			if( s->stop.load() )
				continue;
			std::string payload;
			status = doGet( req, payload );
			bool current = req.gen == s->fetchLastMapsGen.load();
			if( status >= 200 && status < 300 ) {
				if( !current )
					continue; // superseded while in flight - drop silently
				// Plain text, one map name per line; an empty body is valid
				// (nothing finished yet). Reject an HTML body, though - a
				// captive portal / proxy error page answering 200 must never
				// overwrite the good list. Map names never contain '<'.
				if( payload.find( '<' ) != std::string::npos ) {
					fprintf( stderr, "rs_api: rejecting non-lastmaps payload from %s\n",
						req.url.c_str() );
					s->fetchLastMapsResult.store( -1 );
					continue;
				}
				{
					std::lock_guard<std::mutex> lock( s->lastMapsMutex );
					// Unchanged since the last swap: skip the signal so the
					// gametype doesn't re-parse an identical list every interval
					// (same idea as the motd/ranks/mapweapons compare).
					if( payload == s->lastMapsText )
						continue;
					s->lastMapsText.swap( payload );
				}
				s->fetchLastMapsResult.store( 1 );
				continue;
			}
			if( !current )
				continue; // superseded - do not burn retries on a stale fetch
			bool permanent = status >= 400 && status < 500;
			req.attempts++;
			if( permanent || req.attempts >= MAX_ATTEMPTS ) {
				if( status != 404 )
					fprintf( stderr, "rs_api: last-maps fetch failed for good, status %ld: %s\n",
						status, req.url.c_str() );
				s->fetchLastMapsResult.store( -1 );
				continue;
			}
			// transient: fall through to the requeue below
		} else if( req.type == REQ_GET_MAPTOP ) {
			// One player's "/top <map>", keyed by req.slot — same per-slot
			// handshake as REQ_GET_PLAYERREC below. A fetch queued once shutdown
			// is under way is worthless: nobody will ever poll it.
			if( req.slot < 0 || req.slot >= ApiState::RS_PLAYERREC_MAX )
				continue;
			if( s->stop.load() )
				continue;
			std::string payload;
			status = doGet( req, payload );
			bool current = req.gen == s->fetchMapTopGen[req.slot].load();
			if( status >= 200 && status < 300 ) {
				if( !current )
					continue; // superseded (the slot asked again, or its player left)
				// A topscores payload always opens with its "//<map> top scores"
				// header, so anything else is a captive portal / proxy error page
				// answering 200 and must never be tokenised into 0ms "records".
				// An EMPTY body is the API's "no records for this map" and is a
				// legitimate answer, not a failure — pass it through as a good
				// payload so the gametype can say so rather than time out.
				if( !payload.empty() && payload.compare( 0, 2, "//" ) != 0 ) {
					fprintf( stderr, "rs_api: rejecting non-topscores payload from %s\n",
						req.url.c_str() );
					s->fetchMapTopResult[req.slot].store( -1 );
					continue;
				}
				{
					std::lock_guard<std::mutex> lock( s->mapTopMutex );
					s->mapTopText[req.slot].swap( payload );
				}
				// One-shot fetch: always signal 1 on a good body, never dedup on
				// "unchanged". A player who types the same "/top <map>" twice is
				// owed an answer both times, and the script clears its per-player
				// pending flag only on a non-zero poll — suppressing the signal
				// would strand that flag and the command would never reply.
				s->fetchMapTopResult[req.slot].store( 1 );
				continue;
			}
			if( !current )
				continue; // superseded - do not burn retries on a stale fetch
			bool permanent = status >= 400 && status < 500;
			req.attempts++;
			if( permanent || req.attempts >= MAX_ATTEMPTS ) {
				// 404 is the expected "no central records for this map yet"; the
				// gametype turns -1 into "no records found", so it is not logged.
				if( status != 404 )
					fprintf( stderr, "rs_api: map-top fetch failed for good, status %ld: %s\n",
						status, req.url.c_str() );
				s->fetchMapTopResult[req.slot].store( -1 );
				continue;
			}
			// transient: fall through to the requeue below
		} else if( req.type == REQ_GET_PLAYERREC ) {
			// Per-player PB fetch, keyed by req.slot. A fetch queued once
			// shutdown is under way is worthless: nobody will ever poll it.
			if( req.slot < 0 || req.slot >= ApiState::RS_PLAYERREC_MAX )
				continue;
			if( s->stop.load() )
				continue;
			std::string payload;
			status = doGet( req, payload );
			bool current = req.gen == s->fetchPlayerRecGen[req.slot].load();
			if( status >= 200 && status < 300 ) {
				if( !current )
					continue; // superseded (re-join / rename on this slot) - drop
				// The web leads a real record with a "//playerrec" header (an empty
				// body means "this player has no record here"), so anything not
				// "//..." is a captive portal / proxy error page and an empty body
				// is a fail-open "none" - both -> -1 so the gametype keeps the
				// player's existing board seed untouched.
				if( payload.empty() || payload.compare( 0, 2, "//" ) != 0 ) {
					s->fetchPlayerRecResult[req.slot].store( -1 );
					continue;
				}
				{
					std::lock_guard<std::mutex> lock( s->playerRecMutex );
					s->playerRecText[req.slot].swap( payload );
				}
				// Always signal 1 on a good body (no "skip if unchanged" dedup like
				// the map-wide fetches use): this is a ONE-SHOT fetch the script side
				// gates behind a per-player pendingRecordFetch flag it clears only on
				// a non-zero poll. Suppressing the signal for an identical payload
				// would strand that flag true and the gametype would poll forever.
				s->fetchPlayerRecResult[req.slot].store( 1 );
				continue;
			}
			if( !current )
				continue; // superseded - do not burn retries on a stale fetch
			bool permanent = status >= 400 && status < 500;
			req.attempts++;
			if( permanent || req.attempts >= MAX_ATTEMPTS ) {
				// 404 is the expected "this player has no record on this map".
				if( status != 404 )
					fprintf( stderr, "rs_api: player-record fetch failed for good, status %ld: %s\n",
						status, req.url.c_str() );
				s->fetchPlayerRecResult[req.slot].store( -1 );
				continue;
			}
			// transient: fall through to the requeue below
			} else if( req.type == REQ_GET_SAVEDSTART ) {
				// Per-player saved-START fetch, keyed by req.slot - same per-slot
				// handshake as REQ_GET_PLAYERREC above.
				if( req.slot < 0 || req.slot >= ApiState::RS_PLAYERREC_MAX )
					continue;
				if( s->stop.load() )
					continue;
				std::string payload;
				status = doGet( req, payload );
				bool current = req.gen == s->fetchSavedStartGen[req.slot].load();
				if( status >= 200 && status < 300 ) {
					if( !current )
						continue; // superseded (re-join on this slot) - drop
					// The web always leads with a "//starts" header (a bare header =
					// this player has no saved start). Anything not "//..." is a captive
					// portal / proxy error page -> fail-open -1 (stay at map default).
					if( payload.empty() || payload.compare( 0, 2, "//" ) != 0 ) {
						s->fetchSavedStartResult[req.slot].store( -1 );
						continue;
					}
					{
						std::lock_guard<std::mutex> lock( s->savedStartMutex );
						s->savedStartText[req.slot].swap( payload );
					}
					// One-shot fetch: always signal 1 on a good body (the script clears
					// its pendingSavedStartFetch only on a non-zero poll).
					s->fetchSavedStartResult[req.slot].store( 1 );
					continue;
				}
				if( !current )
					continue; // superseded - do not burn retries on a stale fetch
				bool permanent = status >= 400 && status < 500;
				req.attempts++;
				if( permanent || req.attempts >= MAX_ATTEMPTS ) {
					// 404 is the expected "unknown map / no saved start".
					if( status != 404 )
						fprintf( stderr, "rs_api: saved-start fetch failed for good, status %ld: %s\n",
							status, req.url.c_str() );
					s->fetchSavedStartResult[req.slot].store( -1 );
					continue;
				}
				// transient: fall through to the requeue below
			} else if( req.type == REQ_GET_AWARDS ) {
				// Per-player "achievement unlocked" fetch, keyed by req.slot - same
				// per-slot handshake as REQ_GET_SAVEDSTART above.
				if( req.slot < 0 || req.slot >= ApiState::RS_PLAYERREC_MAX )
					continue;
				if( s->stop.load() )
					continue;
				std::string payload;
				status = doGet( req, payload );
				bool current = req.gen == s->fetchAwardsGen[req.slot].load();
				if( status >= 200 && status < 300 ) {
					if( !current )
						continue; // superseded (re-join on this slot) - drop
					// The web always leads with a "//awards" header (a bare header =
					// nothing new). Anything not "//..." is a captive portal / proxy
					// error page -> fail-open -1 (the gametype just polls again later).
					if( payload.empty() || payload.compare( 0, 2, "//" ) != 0 ) {
						s->fetchAwardsResult[req.slot].store( -1 );
						continue;
					}
					{
						std::lock_guard<std::mutex> lock( s->awardsMutex );
						s->awardsText[req.slot].swap( payload );
					}
					// One-shot fetch: always signal 1 on a good body (the script clears
					// its pendingAwardsFetch only on a non-zero poll).
					s->fetchAwardsResult[req.slot].store( 1 );
					continue;
				}
				if( !current )
					continue; // superseded - do not burn retries on a stale fetch
				bool permanent = status >= 400 && status < 500;
				req.attempts++;
				if( permanent || req.attempts >= MAX_ATTEMPTS ) {
					// 404 is the expected "name the web can't use".
					if( status != 404 )
						fprintf( stderr, "rs_api: awards fetch failed for good, status %ld: %s\n",
							status, req.url.c_str() );
					s->fetchAwardsResult[req.slot].store( -1 );
					continue;
				}
				// transient: fall through to the requeue below
		} else {
			if( s->stop.load() && stopDrainFailed ) {
				spoolReport( req );
				continue;
			}
			status = doPost( req );
			if( status >= 200 && status < 300 )
				continue;

			req.attempts++;
			if( status >= 400 && status < 500 ) {
				// The API rejected the body — retrying or spooling an
				// identical payload can never succeed. Log it whole.
				fprintf( stderr, "rs_api: dropping rejected report, status %ld: %s\n",
					status, req.body.c_str() );
				continue;
			}
			if( s->stop.load() ) {
				stopDrainFailed = true;
				spoolReport( req );
				continue;
			}
			// Transient failure with the server still running: retry without
			// an attempt cap — a report is delivered exactly once or spooled,
			// never dropped. The queue is bounded (QUEUE_MAX; overflow spools
			// the evictee) and the pause below keeps the loop cold. Log the
			// first failure, then sparingly.
			if( req.attempts == 1 || req.attempts % 30 == 0 )
				fprintf( stderr, "rs_api: report attempt %d failed, status %ld (will keep retrying): %s\n",
					req.attempts, status, req.url.c_str() );
		}

		// Brief pause, then requeue at the back. The pause is a cv wait so
		// rsApiShutdown's notify_all cuts it short instead of the join eating
		// the sleep remainder.
		{
			std::unique_lock<std::mutex> lock( s->mutex );
			s->cv.wait_for( lock, std::chrono::seconds( 2 ), [s] { return s->stop.load(); } );
			s->queue.push_back( std::move( req ) );
		}
	}
}

// Only ever called from the game's script thread, so plain-pointer init is
// race-free; the worker never touches g_state itself.
ApiState *ensureStarted()
{
	if( !g_state ) {
		curl_global_init( CURL_GLOBAL_DEFAULT );
		g_state = new ApiState();
		g_state->worker = std::thread( workerMain, g_state );
	}
	return g_state;
}

void jsonEscapeInto( std::string &out, const char *s )
{
	for( const unsigned char *p = (const unsigned char *)s; *p; p++ ) {
		unsigned char c = *p;
		switch( c ) {
			case '"': out += "\\\""; break;
			case '\\': out += "\\\\"; break;
			case '\b': out += "\\b"; break;
			case '\f': out += "\\f"; break;
			case '\n': out += "\\n"; break;
			case '\r': out += "\\r"; break;
			case '\t': out += "\\t"; break;
			default:
				if( c < 0x20 ) {
					char buf[8];
					snprintf( buf, sizeof( buf ), "\\u%04x", c );
					out += buf;
				} else {
					out += (char)c;
				}
		}
	}
}

// Stop and join the worker before the library is unloaded, draining whatever
// is still queued. The drain is bounded: fetches are skipped outright, and
// after one failed POST the rest go straight to the on-disk spool — so a dead
// API costs a single curl timeout, not one per queued report.
__attribute__(( destructor )) void rsApiShutdown()
{
	ApiState *s = g_state;
	if( !s )
		return;
	{
		// Set stop under the lock: setting it between the worker's predicate
		// check and its block-on-wait would otherwise lose the wakeup and
		// deadlock the join below.
		std::lock_guard<std::mutex> lock( s->mutex );
		s->stop.store( true );
	}
	s->cv.notify_all();
	if( s->worker.joinable() )
		s->worker.join();
	// s is intentionally leaked; see the ApiState comment.
}

} // namespace

// Enqueue any fire-and-forget POST (shared by all the report natives).
// makeRoomLocked decides what gives way when the queue is full.
static void rsQueuePost( const char *url, const char *token, std::string &&body,
	int type = REQ_POST_REPORT )
{
	ApiState *s = ensureStarted();
	{
		std::lock_guard<std::mutex> lock( s->mutex );
		makeRoomLocked( s );
		s->queue.push_back( ApiRequest{ url, token ? token : "", std::move( body ), 0,
			type, "", 0, 0 } );
	}
	s->cv.notify_one();
}

/*
 * RS_ApiReportRace
 *
 * Queue one finished race for delivery to <url> (the central /api/ingest).
 * cpsCsv is the comma-separated absolute checkpoint times in milliseconds
 * (the finish time is not part of the list). attemptsSinceLast is the number
 * of race STARTS since this player's last flush, including the start that
 * produced this finish (pass a negative value to omit — the API then counts
 * the finish as a single attempt). strafeQuality is the run's average accel
 * efficiency in basis points (0..10000 = 0..100%; negative = omit).
 * maxSpeed/startSpeed are per-RUN snapshots in ups (negative = omit; stored
 * per finish like strafe_quality, never summed). distance/strafes are counter
 * DELTAS accumulated since the player's last flush (units travelled while
 * racing / discrete strafe segments; negative = omit; the API adds them into
 * the run tally like wall_jumps). No-op when url is empty.
 */
void RS_ApiReportRace( const char *url, const char *token, const char *version,
	const char *mapname, const char *player, const char *login,
	int timeMs, int attemptsSinceLast, const char *cpsCsv,
	int wallJumps, int dashes, int prejumpFails, int restarts,
	int strafeQuality, int maxSpeed, int startSpeed, int distance, int strafes )
{
	if( !url || !url[0] || !mapname || !mapname[0] || !player || !player[0] || timeMs <= 0 )
		return;

	std::string body;
	body.reserve( 256 );
	body += "{\"version\":\"";
	jsonEscapeInto( body, version && version[0] ? version : "wsw 2.1" );
	body += "\",\"map\":\"";
	jsonEscapeInto( body, mapname );
	body += "\",\"source\":\"racelog\",\"records\":[{\"name\":\"";
	jsonEscapeInto( body, player );
	body += "\",\"login\":\"";
	jsonEscapeInto( body, login ? login : "" );
	body += "\",\"time\":";
	body += std::to_string( timeMs );
	if( attemptsSinceLast >= 0 ) {
		body += ",\"attempts\":";
		body += std::to_string( attemptsSinceLast );
	}
	body += ",\"checkpoints\":[";

	// keep only well-formed integers from the csv
	bool first = true;
	const char *p = cpsCsv ? cpsCsv : "";
	while( *p ) {
		char *end = nullptr;
		long v = strtol( p, &end, 10 );
		if( end == p )
			break; // malformed; stop rather than guess
		if( !first )
			body += ',';
		body += std::to_string( v );
		first = false;
		p = ( *end == ',' ) ? end + 1 : end;
		if( *end != ',' )
			break;
	}
	body += "]"; // close the checkpoints array

	// Movement / behaviour metrics accumulated since this player's last flush
	// (negative = omit; the API treats a missing field as zero).
	if( wallJumps >= 0 ) { body += ",\"wall_jumps\":"; body += std::to_string( wallJumps ); }
	if( dashes >= 0 ) { body += ",\"dashes\":"; body += std::to_string( dashes ); }
	if( prejumpFails >= 0 ) { body += ",\"prejump_failures\":"; body += std::to_string( prejumpFails ); }
	if( restarts >= 0 ) { body += ",\"restarts\":"; body += std::to_string( restarts ); }
	// Per-run air-strafe quality (accel efficiency) as basis points 0..10000
	// (negative = omit; the API stores it per finish, never summed like the
	// counters above). Snapshot, not a monotonic tally.
	if( strafeQuality >= 0 ) { body += ",\"strafe_quality\":"; body += std::to_string( strafeQuality ); }
	// Per-run speed snapshots in ups (negative = omit; stored per finish).
	if( maxSpeed >= 0 ) { body += ",\"max_speed\":"; body += std::to_string( maxSpeed ); }
	if( startSpeed >= 0 ) { body += ",\"start_speed\":"; body += std::to_string( startSpeed ); }
	// Counter deltas since the last flush (negative = omit; summed into the
	// run tally like the movement counters above).
	if( distance >= 0 ) { body += ",\"distance\":"; body += std::to_string( distance ); }
	if( strafes >= 0 ) { body += ",\"strafes\":"; body += std::to_string( strafes ); }
	body += "}]}";

	rsQueuePost( url, token, std::move( body ) );
}

/*
 * RS_ApiReportAttempts
 *
 * Queue a finish-less attempt flush: <count> race starts by <player> on
 * <mapname> that have no finish report to ride on (the player disconnected
 * or the map ended mid-run). Same idempotency posture as finish reports:
 * bounded retries, dropped on permanent failure.
 */
void RS_ApiReportAttempts( const char *url, const char *token, const char *version,
	const char *mapname, const char *player, const char *login, int count,
	int wallJumps, int dashes, int prejumpFails, int restarts,
	int distance, int strafes )
{
	if( !url || !url[0] || !mapname || !mapname[0] || !player || !player[0] )
		return;
	// A flush is worth sending if there are starts to report OR any movement
	// metric to carry (a lone /kill leaves restarts with no accompanying start).
	if( count <= 0 && wallJumps <= 0 && dashes <= 0 && prejumpFails <= 0 && restarts <= 0
		&& distance <= 0 && strafes <= 0 )
		return;

	std::string body;
	body.reserve( 192 );
	body += "{\"version\":\"";
	jsonEscapeInto( body, version && version[0] ? version : "wsw 2.1" );
	body += "\",\"map\":\"";
	jsonEscapeInto( body, mapname );
	body += "\",\"source\":\"racelog\",\"attempts\":[{\"name\":\"";
	jsonEscapeInto( body, player );
	body += "\",\"login\":\"";
	jsonEscapeInto( body, login ? login : "" );
	body += "\",\"count\":";
	body += std::to_string( count > 0 ? count : 0 );
	if( wallJumps >= 0 ) { body += ",\"wall_jumps\":"; body += std::to_string( wallJumps ); }
	if( dashes >= 0 ) { body += ",\"dashes\":"; body += std::to_string( dashes ); }
	if( prejumpFails >= 0 ) { body += ",\"prejump_failures\":"; body += std::to_string( prejumpFails ); }
	if( restarts >= 0 ) { body += ",\"restarts\":"; body += std::to_string( restarts ); }
	if( distance >= 0 ) { body += ",\"distance\":"; body += std::to_string( distance ); }
	if( strafes >= 0 ) { body += ",\"strafes\":"; body += std::to_string( strafes ); }
	body += "}]}";

	rsQueuePost( url, token, std::move( body ) );
}

/*
 * RS_ApiFlag
 *
 * Queue an in-game "/flag": <player> flags <mapname> for review, POSTed to
 * <url> (the central /api/game/flag). <reason> is one of the API's flag reasons
 * (broken/offensive/wrong_name/duplicate/other); an unknown or empty reason is
 * accepted by the API and coerced to "other". Fire-and-forget, same posture as
 * the finish/attempt reports. No-op when url or mapname is empty.
 */
void RS_ApiFlag( const char *url, const char *token, const char *mapname,
	const char *reason, const char *player, const char *login )
{
	if( !url || !url[0] || !mapname || !mapname[0] )
		return;

	std::string body;
	body.reserve( 192 );
	body += "{\"map\":\"";
	jsonEscapeInto( body, mapname );
	body += "\",\"reason\":\"";
	jsonEscapeInto( body, reason ? reason : "" );
	body += "\",\"player\":\"";
	jsonEscapeInto( body, player ? player : "" );
	body += "\",\"login\":\"";
	jsonEscapeInto( body, login ? login : "" );
	body += "\"}";

	rsQueuePost( url, token, std::move( body ), REQ_POST_LOW );
}

/*
 * RS_ApiReportDuel
 *
 * Queue a concluded 1v1 duel (hrace/duel.as) for POSTing to <url> (the central
 * /api/game/duel). Two players, the map they duelled on, each one's best time
 * in milliseconds and how many counted finishes they put in, plus who won and
 * why it ended.
 *
 * timeA/timeB of 0 means "never finished" and is sent as JSON null rather than
 * a zero: a duel where one player never got round the map is a real result, and
 * a 0 there would read as an impossibly fast run to everything downstream.
 *
 * <winner> is decided by the GAME, not recomputed from the times here or at the
 * far end, because a forfeit is a loss no matter who was faster — the times
 * alone cannot express that. <reason> is map_change|disconnect|forfeit.
 *
 * Fire-and-forget, same posture as the finish and flag reports: nothing reads
 * the reply, and a dropped duel is a duel missing from two profiles rather than
 * anything the players can act on. No-op when url, mapname or either name is
 * empty.
 */
void RS_ApiReportDuel( const char *url, const char *token, const char *version,
	const char *mapname,
	const char *nameA, const char *loginA, int timeA, int finishesA,
	const char *nameB, const char *loginB, int timeB, int finishesB,
	const char *winner, const char *reason, int durationSec )
{
	if( !url || !url[0] || !mapname || !mapname[0] )
		return;
	if( !nameA || !nameA[0] || !nameB || !nameB[0] )
		return;

	std::string body;
	body.reserve( 384 );
	body += "{\"version\":\"";
	jsonEscapeInto( body, version ? version : "" );
	body += "\",\"map\":\"";
	jsonEscapeInto( body, mapname );
	body += "\",\"winner\":\"";
	jsonEscapeInto( body, winner ? winner : "" );
	body += "\",\"reason\":\"";
	jsonEscapeInto( body, reason ? reason : "" );
	body += "\",\"duration\":";
	body += std::to_string( durationSec > 0 ? durationSec : 0 );

	const char *keys[2] = { ",\"a\":{\"player\":\"", ",\"b\":{\"player\":\"" };
	const char *names[2] = { nameA, nameB };
	const char *logins[2] = { loginA, loginB };
	const int times[2] = { timeA, timeB };
	const int finishes[2] = { finishesA, finishesB };

	for( int i = 0; i < 2; i++ ) {
		body += keys[i];
		jsonEscapeInto( body, names[i] );
		body += "\",\"login\":\"";
		jsonEscapeInto( body, logins[i] ? logins[i] : "" );
		body += "\",\"time\":";
		if( times[i] > 0 )
			body += std::to_string( times[i] );
		else
			body += "null";
		body += ",\"finishes\":";
		body += std::to_string( finishes[i] > 0 ? finishes[i] : 0 );
		body += "}";
	}

	body += "}";

	rsQueuePost( url, token, std::move( body ) );
}

/*
 * RS_ApiReportRandomRun
 *
 * Queue a finished run on the meta map (hrace/metamap.as) for POSTing to
 * <url> — the central /api/game/random. This is NOT a record and deliberately
 * does not go through /api/ingest: the course was dealt from <seed> a minute
 * ago and a time on it means nothing without the seed that produced it. The
 * pair is what the seed board keeps, so anyone reading it can deal the same
 * course and race the same run.
 *
 * <pieces> and <route> describe the course the time was set on, so a board can
 * show how long a seed's route actually was rather than implying every seed is
 * the same length.
 *
 * Fire-and-forget, same posture as the finish, flag and duel reports: nothing
 * reads the reply, and a dropped run is one row missing from a board rather
 * than anything a player can act on. No-op when url or name is empty, or when
 * the seed is not a real one.
 */
void RS_ApiReportRandomRun( const char *url, const char *token, const char *version,
	int seed, int timeMs, const char *name, const char *login, int pieces, int route )
{
	if( !url || !url[0] || !name || !name[0] )
		return;
	if( seed <= 0 || timeMs <= 0 )
		return;

	std::string body;
	body.reserve( 256 );
	body += "{\"version\":\"";
	jsonEscapeInto( body, version ? version : "" );
	body += "\",\"seed\":";
	body += std::to_string( seed );
	body += ",\"time\":";
	body += std::to_string( timeMs );
	body += ",\"pieces\":";
	body += std::to_string( pieces > 0 ? pieces : 0 );
	body += ",\"route\":";
	body += std::to_string( route > 0 ? route : 0 );
	body += ",\"player\":\"";
	jsonEscapeInto( body, name );
	body += "\",\"login\":\"";
	jsonEscapeInto( body, login ? login : "" );
	body += "\"}";

	rsQueuePost( url, token, std::move( body ) );
}

/*
 * RS_ApiFetchTop
 *
 * Fetch the map's live top scores from <url> (the central
 * /api/game/topscores endpoint; ?map=<mapname> is appended) and swap the
 * payload — which is byte-format identical to a topscores file — into
 * topscores/race/<mapname>.txt under the mod's write directory. The gametype
 * polls RS_ApiPollTop() and re-runs its normal topscores loader when a fresh
 * payload has landed, so every in-game record display matches the central
 * database. Fire-and-forget; a newer fetch supersedes an in-flight one.
 *
 * The write directory comes from WARSOW_DIR/FS_GAME (set by the Docker
 * image; falls back to /warsow and racemod) because the engine's filesystem
 * API is not callable off the main thread.
 */
void RS_ApiFetchTop( const char *url, const char *token, const char *mapname )
{
	if( !url || !url[0] || !mapname || !mapname[0] )
		return;

	// The map name becomes a file name AND a query value (see rsMapNameOk).
	if( !rsMapNameOk( mapname ) ) {
		fprintf( stderr, "rs_api: refusing top-scores fetch for unsafe map name\n" );
		return;
	}

	const char *base = getenv( "WARSOW_DIR" );
	if( !base || !base[0] )
		base = "/warsow";
	const char *fsgame = getenv( "FS_GAME" );
	if( !fsgame || !fsgame[0] )
		fsgame = "racemod";

	// URL copy percent-encoded; the on-disk copy stays raw so it matches the
	// file name the gametype's own loader/writer uses (hrace/recordtime.as).
	std::string full = std::string( url ) + "?map=" + urlEncode( mapname );
	std::string path = std::string( base ) + "/" + fsgame + "/topscores/race/" + mapname + ".txt";

	ApiState *s = ensureStarted();
	unsigned gen = s->fetchGen.fetch_add( 1 ) + 1;
	{
		std::lock_guard<std::mutex> lock( s->mutex );
		makeRoomLocked( s );
		s->queue.push_back( ApiRequest{ std::move( full ), token ? token : "", "", 0,
			REQ_GET_TOPSCORES, std::move( path ), gen, 0 } );
	}
	s->cv.notify_one();
}

/*
 * RS_ApiPollTop
 *
 * Read-and-clear the fetch outcome: 1 = a fresh top-scores payload was
 * swapped into the map's topscores file (reload it now), -1 = the last fetch
 * failed for good (keep the local file), 0 = nothing new. Called from the
 * gametype's think loop.
 */
int RS_ApiPollTop( void )
{
	ApiState *s = g_state;
	if( !s )
		return 0;
	return s->fetchResult.exchange( 0 );
}

/*
 * RS_ApiReportWrDemo
 *
 * Tell the stats API that a new world record on <mapname> has a downloadable
 * .wd demo at <demoPath> (relative to the game host's demos/ dir; the web
 * builds a download URL from it). Posted to the same /api/ingest endpoint with
 * source "wr_demo"; does not touch the leaderboard. No-op when url is empty.
 */
void RS_ApiReportWrDemo( const char *url, const char *token, const char *version,
	const char *mapname, const char *player, const char *login, int timeMs, const char *demoPath )
{
	if( !url || !url[0] || !mapname || !mapname[0] || !player || !player[0] ||
		timeMs <= 0 || !demoPath || !demoPath[0] )
		return;

	std::string body;
	body.reserve( 256 );
	body += "{\"version\":\"";
	jsonEscapeInto( body, version && version[0] ? version : "wsw 2.1" );
	body += "\",\"map\":\"";
	jsonEscapeInto( body, mapname );
	body += "\",\"source\":\"wr_demo\",\"wr_demo\":{\"name\":\"";
	jsonEscapeInto( body, player );
	body += "\",\"login\":\"";
	jsonEscapeInto( body, login ? login : "" );
	body += "\",\"time\":";
	body += std::to_string( timeMs );
	body += ",\"demo\":\"";
	jsonEscapeInto( body, demoPath );
	body += "\"}}";

	rsQueuePost( url, token, std::move( body ) );
}

/*
 * RS_GhostBegin / RS_GhostFrame / RS_GhostEnd
 *
 * Build a WR ghost upload body incrementally on the script thread (one native
 * call per captured frame) so AngelScript never does an O(n^2) string concat
 * over thousands of frames. Begin resets the accumulator, Frame appends one
 * "[x,y,z,pitch,yaw,roll,vx,vy,vz]", End wraps it into the ingest body and
 * queues the POST to <url> (the central /api/ingest/ghost).
 */
void RS_GhostBegin( void )
{
	g_ghostBuild.clear();
	g_ghostBuild.reserve( 1u << 16 );
	g_ghostBuildFirst = true;
}

void RS_GhostFrame( int x, int y, int z, int pitch, int yaw, int roll, int vx, int vy, int vz, int keys )
{
	if( !g_ghostBuildFirst )
		g_ghostBuild += ',';
	g_ghostBuildFirst = false;
	char buf[112];
	snprintf( buf, sizeof( buf ), "[%d,%d,%d,%d,%d,%d,%d,%d,%d,%d]",
		x, y, z, pitch, yaw, roll, vx, vy, vz, keys );
	g_ghostBuild += buf;
}

void RS_GhostEnd( const char *url, const char *token, const char *version,
	const char *mapname, const char *player, const char *login,
	int timeMs, int hz, const char *cpsCsv )
{
	if( !url || !url[0] || !mapname || !mapname[0] || !player || !player[0] ||
		timeMs <= 0 || g_ghostBuild.empty() ) {
		g_ghostBuild.clear();
		return;
	}

	std::string body;
	body.reserve( g_ghostBuild.size() + 256 );
	body += "{\"version\":\"";
	jsonEscapeInto( body, version && version[0] ? version : "wsw 2.1" );
	body += "\",\"map\":\"";
	jsonEscapeInto( body, mapname );
	body += "\",\"name\":\"";
	jsonEscapeInto( body, player );
	body += "\",\"login\":\"";
	jsonEscapeInto( body, login ? login : "" );
	body += "\",\"time\":";
	body += std::to_string( timeMs );
	body += ",\"hz\":";
	body += std::to_string( hz > 0 ? hz : 25 );
	body += ",\"cps\":[";
	bool first = true;
	const char *p = cpsCsv ? cpsCsv : "";
	while( *p ) {
		char *end = nullptr;
		long v = strtol( p, &end, 10 );
		if( end == p )
			break;
		if( !first )
			body += ',';
		body += std::to_string( v );
		first = false;
		p = ( *end == ',' ) ? end + 1 : end;
		if( *end != ',' )
			break;
	}
	body += "],\"frames\":[";
	body += g_ghostBuild;
	body += "]}";
	g_ghostBuild.clear();

	rsQueuePost( url, token, std::move( body ) );
}

/*
 * RS_ApiFetchGhost / RS_ApiPollGhost
 *
 * Fetch the current WR ghost for <mapname> from <url> (the central
 * /api/game/ghost endpoint; ?map= appended), parse it in the worker, and make
 * it available to the gametype's in-game WR ghost racer. RS_ApiPollGhost()
 * returns 1 when a fresh ghost is loaded (copy it out via the getters below),
 * -1 when the last fetch failed for good (404 = no WR ghost yet), 0 otherwise.
 */
void RS_ApiFetchGhost( const char *url, const char *token, const char *mapname )
{
	if( !url || !url[0] || !mapname || !mapname[0] )
		return;
	if( !rsMapNameOk( mapname ) ) {
		fprintf( stderr, "rs_api: refusing ghost fetch for unsafe map name\n" );
		return;
	}

	std::string full = std::string( url ) + "?map=" + urlEncode( mapname );
	ApiState *s = ensureStarted();
	unsigned gen = s->fetchGhostGen.fetch_add( 1 ) + 1;
	{
		std::lock_guard<std::mutex> lock( s->mutex );
		makeRoomLocked( s );
		s->queue.push_back( ApiRequest{ std::move( full ), token ? token : "", "", 0,
			REQ_GET_GHOST, "", gen, 0 } );
	}
	s->cv.notify_one();
}

int RS_ApiPollGhost( void )
{
	ApiState *s = g_state;
	if( !s )
		return 0;
	return s->fetchGhostResult.exchange( 0 );
}

// Getters for the loaded WR ghost. Called from the script thread after a poll
// of 1; each briefly locks ghostMutex and copies out. The string getters use a
// static buffer the AngelScript wrapper copies immediately (no reentrancy on
// the single script thread).
int RS_GhostLoadedFrames( void )
{
	ApiState *s = g_state;
	if( !s )
		return 0;
	std::lock_guard<std::mutex> lock( s->ghostMutex );
	return s->ghostFrameCount;
}

int RS_GhostLoadedHz( void )
{
	ApiState *s = g_state;
	if( !s )
		return 0;
	std::lock_guard<std::mutex> lock( s->ghostMutex );
	return s->ghostHz;
}

int RS_GhostLoadedTime( void )
{
	ApiState *s = g_state;
	if( !s )
		return 0;
	std::lock_guard<std::mutex> lock( s->ghostMutex );
	return s->ghostTime;
}

const char *RS_GhostLoadedName( void )
{
	static std::string buf;
	ApiState *s = g_state;
	if( !s ) {
		buf.clear();
		return buf.c_str();
	}
	std::lock_guard<std::mutex> lock( s->ghostMutex );
	buf = s->ghostName;
	return buf.c_str();
}

const char *RS_GhostLoadedCps( void )
{
	static std::string buf;
	ApiState *s = g_state;
	if( !s ) {
		buf.clear();
		return buf.c_str();
	}
	std::lock_guard<std::mutex> lock( s->ghostMutex );
	buf = s->ghostCps;
	return buf.c_str();
}

const char *RS_GhostFrameAt( int i )
{
	static char buf[128];
	buf[0] = '\0';
	ApiState *s = g_state;
	if( !s )
		return buf;
	std::lock_guard<std::mutex> lock( s->ghostMutex );
	if( i < 0 || i >= s->ghostFrameCount || (size_t)( i * 9 + 8 ) >= s->ghostFrames.size() )
		return buf;
	const int *f = &s->ghostFrames[(size_t)i * 9];
	snprintf( buf, sizeof( buf ), "%d %d %d %d %d %d %d %d %d",
		f[0], f[1], f[2], f[3], f[4], f[5], f[6], f[7], f[8] );
	return buf;
}

/*
 * RS_ApiFetchBlocked / RS_ApiPollBlocked / RS_BlockedListText
 *
 * Fetch the central map blocklist from <url> (the public
 * /api/game/blocked-maps endpoint: plain text, one lowercased map name per
 * line, empty body = nothing blocked) into memory. RS_ApiPollBlocked() returns
 * 1 when a fresh list has landed (read it with RS_BlockedListText and parse it),
 * -1 when the last fetch failed for good, 0 otherwise. The gametype refreshes
 * this every ~30s so a map blocked in the web admin drops out of the in-game
 * vote pool without a server restart. A newer fetch supersedes an in-flight one;
 * a failed fetch leaves the last good list in place. No-op when url is empty.
 */
void RS_ApiFetchBlocked( const char *url, const char *token )
{
	if( !url || !url[0] )
		return;

	ApiState *s = ensureStarted();
	unsigned gen = s->fetchBlockedGen.fetch_add( 1 ) + 1;
	{
		std::lock_guard<std::mutex> lock( s->mutex );
		makeRoomLocked( s );
		s->queue.push_back( ApiRequest{ url, token ? token : "", "", 0,
			REQ_GET_BLOCKED, "", gen, 0 } );
	}
	s->cv.notify_one();
}

int RS_ApiPollBlocked( void )
{
	ApiState *s = g_state;
	if( !s )
		return 0;
	return s->fetchBlockedResult.exchange( 0 );
}

// Copy out the last-fetched blocklist text. Called from the script thread after
// a poll of 1; the AngelScript wrapper copies the static buffer immediately (no
// reentrancy on the single script thread).
const char *RS_BlockedListText( void )
{
	static std::string buf;
	ApiState *s = g_state;
	if( !s ) {
		buf.clear();
		return buf.c_str();
	}
	std::lock_guard<std::mutex> lock( s->blockedMutex );
	buf = s->blockedText;
	return buf.c_str();
}

/*
 * RS_ApiFetchMapWeapons / RS_ApiPollMapWeapons / RS_MapWeaponsText
 *
 * Fetch the per-map weapon table from <url> (the public /api/game/map-weapons
 * endpoint: plain text, one "<map> code code ..." line per map, a bare name =
 * strafe) into memory. RS_ApiPollMapWeapons() returns 1 when a CHANGED table has
 * landed (read it with RS_MapWeaponsText and parse it), -1 when the last fetch
 * failed for good, 0 otherwise. The gametype refreshes this rarely (the table
 * only moves when the maps are re-scanned) so `callvote randmap rl` / `randmap
 * strafe` can filter the vote pool by what a map plays like. A newer fetch
 * supersedes an in-flight one; a failed fetch leaves the last good table in
 * place. No-op when url is empty.
 */
void RS_ApiFetchMapWeapons( const char *url, const char *token )
{
	if( !url || !url[0] )
		return;

	ApiState *s = ensureStarted();
	unsigned gen = s->fetchMapWeaponsGen.fetch_add( 1 ) + 1;
	{
		std::lock_guard<std::mutex> lock( s->mutex );
		makeRoomLocked( s );
		s->queue.push_back( ApiRequest{ url, token ? token : "", "", 0,
			REQ_GET_MAPWEAPONS, "", gen, 0 } );
	}
	s->cv.notify_one();
}

int RS_ApiPollMapWeapons( void )
{
	ApiState *s = g_state;
	if( !s )
		return 0;
	return s->fetchMapWeaponsResult.exchange( 0 );
}

// Copy out the last-fetched map-weapons table. Called from the script thread
// after a poll of 1; the AngelScript wrapper copies the static buffer
// immediately (no reentrancy on the single script thread).
const char *RS_MapWeaponsText( void )
{
	static std::string buf;
	ApiState *s = g_state;
	if( !s ) {
		buf.clear();
		return buf.c_str();
	}
	std::lock_guard<std::mutex> lock( s->mapWeaponsMutex );
	buf = s->mapWeaponsText;
	return buf.c_str();
}

/*
 * RS_ApiFetchLastMaps / RS_ApiPollLastMaps / RS_LastMapsText
 *
 * Fetch the recently-played map list from <url> (the public /api/game/last-maps
 * endpoint: plain text, one lowercased map name per line, most-recent first,
 * empty body = nothing finished yet) into memory. RS_ApiPollLastMaps() returns 1
 * when a CHANGED list has landed (read it with RS_LastMapsText and parse it), -1
 * when the last fetch failed for good, 0 otherwise. The gametype (hrace/
 * lastmaps.as) refreshes this every ~60s so the in-game /lastmaps command answers
 * instantly from the cached list. A newer fetch supersedes an in-flight one; a
 * failed fetch leaves the last good list in place. No-op when url is empty.
 */
void RS_ApiFetchLastMaps( const char *url, const char *token )
{
	if( !url || !url[0] )
		return;

	ApiState *s = ensureStarted();
	unsigned gen = s->fetchLastMapsGen.fetch_add( 1 ) + 1;
	{
		std::lock_guard<std::mutex> lock( s->mutex );
		makeRoomLocked( s );
		s->queue.push_back( ApiRequest{ url, token ? token : "", "", 0,
			REQ_GET_LASTMAPS, "", gen, 0 } );
	}
	s->cv.notify_one();
}

int RS_ApiPollLastMaps( void )
{
	ApiState *s = g_state;
	if( !s )
		return 0;
	return s->fetchLastMapsResult.exchange( 0 );
}

// Copy out the last-fetched recently-played list. Called from the script thread
// after a poll of 1; the AngelScript wrapper copies the static buffer immediately
// (no reentrancy on the single script thread).
const char *RS_LastMapsText( void )
{
	static std::string buf;
	ApiState *s = g_state;
	if( !s ) {
		buf.clear();
		return buf.c_str();
	}
	std::lock_guard<std::mutex> lock( s->lastMapsMutex );
	buf = s->lastMapsText;
	return buf.c_str();
}

/*
 * RS_ApiFetchMotd / RS_ApiPollMotd / RS_MotdText
 *
 * Fetch the central message of the day from <url> (the public /api/game/motd
 * endpoint: an "RSMOTD" header line, then the text verbatim — possibly empty,
 * meaning "show no MOTD") into memory. RS_ApiPollMotd() returns 1 when a
 * CHANGED payload has landed (read it with RS_MotdText and set sv_MOTDString),
 * -1 when the last fetch failed for good, 0 otherwise. The gametype refreshes
 * this every ~60s so an MOTD edited in the web admin shows to newly connecting
 * players without a server restart. A newer fetch supersedes an in-flight one;
 * a failed fetch leaves the last good text (and thus the cvar) in place.
 * No-op when url is empty.
 */
void RS_ApiFetchMotd( const char *url, const char *token )
{
	if( !url || !url[0] )
		return;

	ApiState *s = ensureStarted();
	unsigned gen = s->fetchMotdGen.fetch_add( 1 ) + 1;
	{
		std::lock_guard<std::mutex> lock( s->mutex );
		makeRoomLocked( s );
		s->queue.push_back( ApiRequest{ url, token ? token : "", "", 0,
			REQ_GET_MOTD, "", gen, 0 } );
	}
	s->cv.notify_one();
}

int RS_ApiPollMotd( void )
{
	ApiState *s = g_state;
	if( !s )
		return 0;
	return s->fetchMotdResult.exchange( 0 );
}

// Copy out the last-fetched MOTD text (header stripped). Called from the script
// thread after a poll of 1; the AngelScript wrapper copies the static buffer
// immediately (no reentrancy on the single script thread). The web already
// sanitizes on save, but the text ends up inside the quoted argument of the
// engine's `motd 1 "<text>"` game command, so defend here too: a double quote
// becomes a single quote and control characters other than newline are
// dropped. The engine itself truncates at MAX_MOTD_LEN (1024).
const char *RS_MotdText( void )
{
	static std::string buf;
	buf.clear();
	ApiState *s = g_state;
	if( !s )
		return buf.c_str();
	std::lock_guard<std::mutex> lock( s->motdMutex );
	if( s->motdRaw.compare( 0, 7, "RSMOTD\n" ) != 0 )
		return buf.c_str(); // never fetched
	buf.reserve( s->motdRaw.size() );
	for( size_t i = 7; i < s->motdRaw.size(); i++ ) {
		unsigned char c = (unsigned char)s->motdRaw[i];
		if( c == '"' )
			buf += '\'';
		else if( c == '\n' || c >= 0x20 )
			buf += (char)c;
	}
	return buf.c_str();
}

/*
 * RS_ApiFetchAnnounce / RS_ApiPollAnnounce / RS_AnnounceText
 *
 * Fetch the rotating in-game announcements from <url> (the public
 * /api/game/announcements endpoint: an "RSANN" header line, then one message
 * per following line — possibly none, meaning "no announcements") into memory.
 * RS_ApiPollAnnounce() returns 1 when a CHANGED payload has landed (read it
 * with RS_AnnounceText, split on newlines and rotate), -1 when the last fetch
 * failed for good, 0 otherwise. The gametype refreshes this every ~60s so a
 * message edited in the web admin rotates in without a server restart. A newer
 * fetch supersedes an in-flight one; a failed fetch leaves the last good list
 * in place. No-op when url is empty. Same handshake as RS_ApiFetchMotd.
 */
void RS_ApiFetchAnnounce( const char *url, const char *token )
{
	if( !url || !url[0] )
		return;

	ApiState *s = ensureStarted();
	unsigned gen = s->fetchAnnounceGen.fetch_add( 1 ) + 1;
	{
		std::lock_guard<std::mutex> lock( s->mutex );
		makeRoomLocked( s );
		s->queue.push_back( ApiRequest{ url, token ? token : "", "", 0,
			REQ_GET_ANNOUNCE, "", gen, 0 } );
	}
	s->cv.notify_one();
}

int RS_ApiPollAnnounce( void )
{
	ApiState *s = g_state;
	if( !s )
		return 0;
	return s->fetchAnnounceResult.exchange( 0 );
}

// Copy out the last-fetched announcement list (header stripped). Called from the
// script thread after a poll of 1; the AngelScript wrapper copies the static
// buffer immediately (no reentrancy on the single script thread). Newlines are
// KEPT — they separate the individual messages the gametype rotates through —
// while other control characters are dropped. Quotes are left intact: the text
// goes straight to G_PrintMsg, not into a quoted game command.
const char *RS_AnnounceText( void )
{
	static std::string buf;
	buf.clear();
	ApiState *s = g_state;
	if( !s )
		return buf.c_str();
	std::lock_guard<std::mutex> lock( s->announceMutex );
	if( s->announceRaw.compare( 0, 6, "RSANN\n" ) != 0 )
		return buf.c_str(); // never fetched
	buf.reserve( s->announceRaw.size() );
	for( size_t i = 6; i < s->announceRaw.size(); i++ ) {
		unsigned char c = (unsigned char)s->announceRaw[i];
		if( c == '\n' || c >= 0x20 )
			buf += (char)c;
	}
	return buf.c_str();
}

/*
 * RS_ApiFetchRanks / RS_ApiPollRanks / RS_RanksText
 *
 * Fetch the map's live global ranks from <url> (the central /api/game/ranks
 * endpoint; ?map=<mapname> is appended) into memory. Unlike topscores (top-50),
 * this lists EVERY finisher so the in-game scoreboard can show a true rank for
 * players ranked past 50. RS_ApiPollRanks() returns 1 when a CHANGED payload has
 * landed (read it with RS_RanksText and re-apply it to the connected players),
 * -1 when the last fetch failed for good (404 = no records for this map yet), 0
 * otherwise. The gametype (hrace/ranks.as) refreshes this ~60s. A newer fetch
 * supersedes an in-flight one; a failed fetch leaves the last good blob in
 * place. No-op when url is empty.
 */
void RS_ApiFetchRanks( const char *url, const char *token, const char *mapname )
{
	if( !url || !url[0] || !mapname || !mapname[0] )
		return;

	// The map name rides in the query string, percent-encoded (see rsMapNameOk).
	if( !rsMapNameOk( mapname ) ) {
		fprintf( stderr, "rs_api: refusing ranks fetch for unsafe map name\n" );
		return;
	}

	std::string full = std::string( url ) + "?map=" + urlEncode( mapname );
	ApiState *s = ensureStarted();
	unsigned gen = s->fetchRanksGen.fetch_add( 1 ) + 1;
	{
		std::lock_guard<std::mutex> lock( s->mutex );
		makeRoomLocked( s );
		s->queue.push_back( ApiRequest{ std::move( full ), token ? token : "", "", 0,
			REQ_GET_RANKS, "", gen, 0 } );
	}
	s->cv.notify_one();
}

int RS_ApiPollRanks( void )
{
	ApiState *s = g_state;
	if( !s )
		return 0;
	return s->fetchRanksResult.exchange( 0 );
}

// Copy out the last-fetched ranks blob. Called from the script thread after a
// poll of 1; the AngelScript wrapper copies the static buffer immediately (no
// reentrancy on the single script thread).
const char *RS_RanksText( void )
{
	static std::string buf;
	ApiState *s = g_state;
	if( !s ) {
		buf.clear();
		return buf.c_str();
	}
	std::lock_guard<std::mutex> lock( s->ranksMutex );
	buf = s->ranksText;
	return buf.c_str();
}


/*
 * RS_ApiFetchPlayerRecord / RS_ApiPollPlayerRecord / RS_PlayerRecordText
 *
 * Fetch ONE player's personal best on <mapname> from <url> (the central
 * /api/game/player-record endpoint; ?map=<map>&name=<urlencoded cleanName> is
 * appended) into a PER-PLAYER slot (keyed by playerNum), so the gametype
 * (hrace/playerrecord.as) can seed that player's best_recordTime - rank, finish
 * time AND checkpoint splits - the moment they join. Unlike the map-wide fetches
 * above (one shared slot), several joining players can be in flight at once.
 * RS_ApiPollPlayerRecord(playerNum) returns 1 when a fresh payload has landed for
 * that slot (read it with RS_PlayerRecordText(playerNum) and parse it), -1 when
 * the last fetch failed for good OR the player has no record here (404 / empty
 * body - both fail-open: keep the board seed), 0 otherwise. A newer fetch on the
 * same slot (re-join / rename) supersedes an in-flight one. No-op when url is
 * empty. The player name is URL-encoded (it can carry spaces / '&' / UTF-8).
 */
void RS_ApiFetchPlayerRecord( const char *url, const char *token, const char *mapname,
	const char *cleanName, int playerNum )
{
	if( !url || !url[0] || !mapname || !mapname[0] || !cleanName )
		return;
	if( playerNum < 0 || playerNum >= ApiState::RS_PLAYERREC_MAX )
		return;

	// Both the map name and the player nick ride in the query string; both are
	// percent-encoded below, and the map name is guarded too (rsMapNameOk).
	if( !rsMapNameOk( mapname ) ) {
		fprintf( stderr, "rs_api: refusing player-record fetch for unsafe map name\n" );
		return;
	}

	std::string full = std::string( url ) + "?map=" + urlEncode( mapname ) + "&name=" + urlEncode( cleanName );
	ApiState *s = ensureStarted();
	// Bump the slot's generation (supersedes any in-flight fetch), THEN clear any
	// stale result still sitting in the slot. This matters because slots are
	// REUSED across players: if the previous occupant's fetch completed but they
	// left before their poll consumed the result, the new occupant's first poll
	// would otherwise read that stale 1 and apply the PREVIOUS player's record.
	// Clearing here (after the gen bump, so a concurrent completion of the old
	// fetch sees the new gen and drops) guarantees the poller returns 0 until THIS
	// fetch lands. Order is load-bearing: gen first, result second.
	unsigned gen = s->fetchPlayerRecGen[playerNum].fetch_add( 1 ) + 1;
	s->fetchPlayerRecResult[playerNum].store( 0 );
	{
		std::lock_guard<std::mutex> lock( s->mutex );
		makeRoomLocked( s );
		s->queue.push_back( ApiRequest{ std::move( full ), token ? token : "", "", 0,
			REQ_GET_PLAYERREC, "", gen, playerNum } );
	}
	s->cv.notify_one();
}

int RS_ApiPollPlayerRecord( int playerNum )
{
	ApiState *s = g_state;
	if( !s || playerNum < 0 || playerNum >= ApiState::RS_PLAYERREC_MAX )
		return 0;
	return s->fetchPlayerRecResult[playerNum].exchange( 0 );
}

// Copy out the last-fetched per-player record payload for a slot. Called from
// the script thread after a poll of 1; the AngelScript wrapper copies the static
// buffer immediately (no reentrancy on the single script thread).
const char *RS_PlayerRecordText( int playerNum )
{
	static std::string buf;
	ApiState *s = g_state;
	if( !s || playerNum < 0 || playerNum >= ApiState::RS_PLAYERREC_MAX ) {
		buf.clear();
		return buf.c_str();
	}
	std::lock_guard<std::mutex> lock( s->playerRecMutex );
	buf = s->playerRecText[playerNum];
	return buf.c_str();
}


/*
 * RS_ApiFetchMapTop / RS_ApiPollMapTop / RS_MapTopText
 *
 * Fetch ANOTHER map's top board on behalf of ONE player — the in-game
 * "/top <map>" — from <url> (the public /api/game/topscores endpoint;
 * ?map=<mapname> is appended), keyed by playerNum into a per-slot buffer.
 * RS_ApiPollMapTop(i) returns 1 when that player's board has landed (read it
 * with RS_MapTopText(i) and tokenise it — the payload is byte-identical to a
 * topscores file, so the gametype's own parser handles it), -1 when the fetch
 * failed for good, 0 while it is still in flight.
 *
 * This exists instead of pointing RS_ApiFetchTop at an arbitrary map because
 * that native is the CURRENT map's board: it writes a file the level loader
 * re-reads, and its single shared fetchGen/fetchResult also gates the pending
 * record announce. See the fetchMapTopGen comment in ApiState.
 *
 * The board is held in memory and never written to disk: these are maps this
 * server is not playing, and a player-typed command should not be able to
 * create files under topscores/race/.
 *
 * No-op when url is empty (a server with no central API keeps reading its local
 * topscores files, which is the only board it has).
 */
void RS_ApiFetchMapTop( const char *url, const char *token, const char *mapname, int playerNum )
{
	if( !url || !url[0] || !mapname || !mapname[0] )
		return;
	if( playerNum < 0 || playerNum >= ApiState::RS_PLAYERREC_MAX )
		return;

	// The map name here comes from a PLAYER, not from the level: guard it before
	// it becomes a query value (the gametype checks too — this is the backstop
	// every other native-facing map name already gets).
	if( !rsMapNameOk( mapname ) ) {
		fprintf( stderr, "rs_api: refusing map-top fetch for unsafe map name\n" );
		return;
	}

	std::string full = std::string( url ) + "?map=" + urlEncode( mapname );
	ApiState *s = ensureStarted();
	// Bump the generation first, THEN clear any stale result — the same
	// load-bearing order as RS_ApiFetchPlayerRecord, and for the same reason:
	// slots are reused, so a previous occupant's completed-but-unpolled result
	// must not be read by whoever holds the slot next.
	unsigned gen = s->fetchMapTopGen[playerNum].fetch_add( 1 ) + 1;
	s->fetchMapTopResult[playerNum].store( 0 );
	{
		std::lock_guard<std::mutex> lock( s->mutex );
		makeRoomLocked( s );
		s->queue.push_back( ApiRequest{ std::move( full ), token ? token : "", "", 0,
			REQ_GET_MAPTOP, "", gen, playerNum } );
	}
	s->cv.notify_one();
}

int RS_ApiPollMapTop( int playerNum )
{
	ApiState *s = g_state;
	if( !s || playerNum < 0 || playerNum >= ApiState::RS_PLAYERREC_MAX )
		return 0;
	return s->fetchMapTopResult[playerNum].exchange( 0 );
}

// Copy out the last-fetched board for a slot. Called from the script thread
// after a poll of 1; the AngelScript wrapper copies the static buffer
// immediately (no reentrancy on the single script thread).
const char *RS_MapTopText( int playerNum )
{
	static std::string buf;
	ApiState *s = g_state;
	if( !s || playerNum < 0 || playerNum >= ApiState::RS_PLAYERREC_MAX ) {
		buf.clear();
		return buf.c_str();
	}
	std::lock_guard<std::mutex> lock( s->mapTopMutex );
	buf = s->mapTopText[playerNum];
	return buf.c_str();
}

/*
 * RS_ApiFetchSavedStart / RS_ApiPollSavedStart / RS_SavedStartText
 *
 * Per-player fetch of ONE player's saved start(s) on <mapname> from <url> (the
 * central /api/game/saved-start endpoint; ?map=<map>&name=<urlencoded name> is
 * appended), keyed by playerNum into a per-slot buffer - the exact shape of the
 * player-record trio above, so several joiners can be in flight at once. The
 * gametype (hrace/savedstarts.as) parses the "//starts" payload and teleports
 * the player to their saved spot. RS_ApiPollSavedStart(playerNum) returns 1 when
 * a fresh payload landed, -1 on a hard failure / unknown map (fail-open), else 0.
 */
void RS_ApiFetchSavedStart( const char *url, const char *token, const char *mapname,
	const char *cleanName, int playerNum )
{
	if( !url || !url[0] || !mapname || !mapname[0] || !cleanName )
		return;
	if( playerNum < 0 || playerNum >= ApiState::RS_PLAYERREC_MAX )
		return;

	// Map name rides in the query string - same guard as the other map fetches;
	// both it and the player name are percent-encoded below.
	if( !rsMapNameOk( mapname ) ) {
		fprintf( stderr, "rs_api: refusing saved-start fetch for unsafe map name\n" );
		return;
	}

	std::string full = std::string( url ) + "?map=" + urlEncode( mapname ) + "&name=" + urlEncode( cleanName );
	ApiState *s = ensureStarted();
	// gen first, result second (see RS_ApiFetchPlayerRecord): slots are reused
	// across players, so clear any stale result the previous occupant left behind.
	unsigned gen = s->fetchSavedStartGen[playerNum].fetch_add( 1 ) + 1;
	s->fetchSavedStartResult[playerNum].store( 0 );
	{
		std::lock_guard<std::mutex> lock( s->mutex );
		makeRoomLocked( s );
		s->queue.push_back( ApiRequest{ std::move( full ), token ? token : "", "", 0,
			REQ_GET_SAVEDSTART, "", gen, playerNum } );
	}
	s->cv.notify_one();
}

int RS_ApiPollSavedStart( int playerNum )
{
	ApiState *s = g_state;
	if( !s || playerNum < 0 || playerNum >= ApiState::RS_PLAYERREC_MAX )
		return 0;
	return s->fetchSavedStartResult[playerNum].exchange( 0 );
}

const char *RS_SavedStartText( int playerNum )
{
	static std::string buf;
	ApiState *s = g_state;
	if( !s || playerNum < 0 || playerNum >= ApiState::RS_PLAYERREC_MAX ) {
		buf.clear();
		return buf.c_str();
	}
	std::lock_guard<std::mutex> lock( s->savedStartMutex );
	buf = s->savedStartText[playerNum];
	return buf.c_str();
}

/*
 * RS_ApiFetchAwards / RS_ApiPollAwards / RS_AwardsText
 *
 * Per-player fetch of fresh "achievement unlocked" rows from <url> (the
 * central /api/game/awards endpoint), keyed by playerNum into a per-slot
 * buffer - the exact shape of the saved-start trio above. `after` is the
 * game-side high-water award row id (?name=<urlencoded>&after=<id> is
 * appended); a NEGATIVE after asks the seed variant (?seed=1), which answers
 * with just the newest row so the gametype can set its mark on join without
 * replaying the player's award history. The gametype (hrace/awards.as) parses
 * the "//awards" payload and pops the announcements. RS_ApiPollAwards
 * (playerNum) returns 1 when a fresh payload landed, -1 on a hard failure
 * (fail-open - poll again next interval), else 0.
 */
void RS_ApiFetchAwards( const char *url, const char *token, const char *cleanName,
	int after, int playerNum )
{
	if( !url || !url[0] || !cleanName || !cleanName[0] )
		return;
	if( playerNum < 0 || playerNum >= ApiState::RS_PLAYERREC_MAX )
		return;

	std::string full = std::string( url ) + "?name=" + urlEncode( cleanName );
	if( after < 0 )
		full += "&seed=1";
	else
		full += "&after=" + std::to_string( after );
	ApiState *s = ensureStarted();
	// gen first, result second (see RS_ApiFetchPlayerRecord): slots are reused
	// across players, so clear any stale result the previous occupant left behind.
	unsigned gen = s->fetchAwardsGen[playerNum].fetch_add( 1 ) + 1;
	s->fetchAwardsResult[playerNum].store( 0 );
	{
		std::lock_guard<std::mutex> lock( s->mutex );
		makeRoomLocked( s );
		s->queue.push_back( ApiRequest{ std::move( full ), token ? token : "", "", 0,
			REQ_GET_AWARDS, "", gen, playerNum } );
	}
	s->cv.notify_one();
}

int RS_ApiPollAwards( int playerNum )
{
	ApiState *s = g_state;
	if( !s || playerNum < 0 || playerNum >= ApiState::RS_PLAYERREC_MAX )
		return 0;
	return s->fetchAwardsResult[playerNum].exchange( 0 );
}

const char *RS_AwardsText( int playerNum )
{
	static std::string buf;
	ApiState *s = g_state;
	if( !s || playerNum < 0 || playerNum >= ApiState::RS_PLAYERREC_MAX ) {
		buf.clear();
		return buf.c_str();
	}
	std::lock_guard<std::mutex> lock( s->awardsMutex );
	buf = s->awardsText[playerNum];
	return buf.c_str();
}

/*
 * RS_ApiSaveStart - fire-and-forget POST of a player's saved start to <url>
 * (/api/ingest/saved-start), or a DELETE of that direction when coords is empty.
 * Same queued-POST path as RS_ApiFlag. `coords` is a pre-formatted, purely
 * numeric "x y z pitch yaw roll" string built by the gametype.
 */
void RS_ApiSaveStart( const char *url, const char *token, const char *mapname,
	const char *player, const char *login, const char *mode, const char *coords )
{
	if( !url || !url[0] || !mapname || !mapname[0] || !player || !player[0] )
		return;

	std::string body;
	body.reserve( 192 );
	body += "{\"map\":\"";
	jsonEscapeInto( body, mapname );
	body += "\",\"name\":\"";
	jsonEscapeInto( body, player );
	body += "\",\"login\":\"";
	jsonEscapeInto( body, login ? login : "" );
	body += "\",\"mode\":\"";
	jsonEscapeInto( body, mode ? mode : "" );
	body += "\",\"coords\":\"";
	jsonEscapeInto( body, coords ? coords : "" );
	body += "\"}";

	rsQueuePost( url, token, std::move( body ), REQ_POST_LOW );
}


/*
 * RS_ApiFetchTourney / RS_ApiPollTourney / RS_TourneyText
 *
 * Fetch the current (or next) tournament and its map pool from <url> (the
 * public /api/game/tournament endpoint) into memory. RS_ApiPollTourney()
 * returns 1 when a CHANGED payload has landed (read it with RS_TourneyText),
 * -1 when the last fetch failed for good, 0 otherwise. Same shared, deduped,
 * once-per-interval shape as RS_ApiFetchLastMaps: the payload only moves when
 * an admin edits the calendar or a tournament rolls over.
 */
void RS_ApiFetchTourney( const char *url, const char *token )
{
	if( !url || !url[0] )
		return;

	ApiState *s = ensureStarted();
	unsigned gen = s->fetchTourneyGen.fetch_add( 1 ) + 1;
	{
		std::lock_guard<std::mutex> lock( s->mutex );
		makeRoomLocked( s );
		s->queue.push_back( ApiRequest{ url, token ? token : "", "", 0,
			REQ_GET_TOURNEY, "", gen, 0 } );
	}
	s->cv.notify_one();
}

int RS_ApiPollTourney( void )
{
	ApiState *s = g_state;
	if( !s )
		return 0;
	return s->fetchTourneyResult.exchange( 0 );
}

// Copy out the last-fetched tournament payload (header line included). Called
// from the script thread after a poll of 1; the AngelScript wrapper copies the
// static buffer immediately (no reentrancy on the single script thread).
const char *RS_TourneyText( void )
{
	static std::string buf;
	ApiState *s = g_state;
	if( !s ) {
		buf.clear();
		return buf.c_str();
	}
	std::lock_guard<std::mutex> lock( s->tourneyMutex );
	buf = s->tourneyText;
	return buf.c_str();
}

/*
 * RS_ApiTourneyJoin / RS_ApiPollTourneyJoin / RS_TourneyJoinText
 *
 * Redeem a tournament entry code (or, with an empty code, enrol outright) for
 * one player. POSTs {code, name, login} to <url> (/api/game/tournament/join,
 * server-token authed) and captures the REPLY per player slot — the reply is
 * the point, because the player has to be told whether it worked.
 *
 * RS_ApiPollTourneyJoin(playerNum) returns 1 when a reply landed (read it with
 * RS_TourneyJoinText(playerNum)), -1 on failure, 0 while still in flight. The
 * reply is the "RSTJOIN" payload: header line, then "ok" or "err", then the
 * lines to print. Never retried: this is a deliberate, repeatable player
 * action, and a reply arriving minutes later would print to whoever now holds
 * the slot.
 */
void RS_ApiTourneyJoin( const char *url, const char *token, const char *code,
	const char *player, const char *login, int playerNum )
{
	if( !url || !url[0] || !player || !player[0] )
		return;
	if( playerNum < 0 || playerNum >= ApiState::RS_PLAYERREC_MAX )
		return;

	std::string body;
	body.reserve( 192 );
	body += "{\"code\":\"";
	jsonEscapeInto( body, code ? code : "" );
	body += "\",\"name\":\"";
	jsonEscapeInto( body, player );
	body += "\",\"login\":\"";
	jsonEscapeInto( body, login ? login : "" );
	body += "\"}";

	ApiState *s = ensureStarted();
	// gen first, result second (see RS_ApiFetchPlayerRecord): slots are reused
	// across players, so clear any stale result the previous occupant left behind.
	unsigned gen = s->fetchTJoinGen[playerNum].fetch_add( 1 ) + 1;
	s->fetchTJoinResult[playerNum].store( 0 );
	{
		std::lock_guard<std::mutex> lock( s->mutex );
		makeRoomLocked( s );
		s->queue.push_back( ApiRequest{ url, token ? token : "", std::move( body ), 0,
			REQ_POST_TJOIN, "", gen, playerNum } );
	}
	s->cv.notify_one();
}

int RS_ApiPollTourneyJoin( int playerNum )
{
	ApiState *s = g_state;
	if( !s || playerNum < 0 || playerNum >= ApiState::RS_PLAYERREC_MAX )
		return 0;
	return s->fetchTJoinResult[playerNum].exchange( 0 );
}

const char *RS_TourneyJoinText( int playerNum )
{
	static std::string buf;
	ApiState *s = g_state;
	if( !s || playerNum < 0 || playerNum >= ApiState::RS_PLAYERREC_MAX ) {
		buf.clear();
		return buf.c_str();
	}
	std::lock_guard<std::mutex> lock( s->tjoinMutex );
	buf = s->tjoinText[playerNum];
	return buf.c_str();
}
