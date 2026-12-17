/*
 * Per-node signature test for the mesh (RSM2). Links the REAL g_rs_mirror.cpp,
 * configures it as node HOST with the public keys of nodes AAA and BBB, then
 * sends it hand-built datagrams over loopback and checks, through the same
 * natives the gametype uses, exactly which ones were accepted.
 *
 *   g++ -std=c++11 -O1 -g -pthread -o t mirror_ed25519_test.cpp \
 *       ../server/enginepatches/g_rs_mirror.cpp -lcrypto && ./t
 */
#include <arpa/inet.h>
#include <sys/socket.h>
#include <unistd.h>

#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <string>
#include <thread>

#include <openssl/evp.h>
#include <openssl/hmac.h>

void RS_MirrorConfigure( const char *tag, const char *secret, int port, const char *peers, const char *map );
int RS_MirrorRefresh( void );
int RS_MirrorNextEvent( void );
const char *RS_MirrorEventServer( void );
const char *RS_MirrorEventName( void );
const char *RS_MirrorEventText( void );

static std::string hex( const unsigned char *b, size_t n )
{
	static const char d[] = "0123456789abcdef";
	std::string o;
	for( size_t i = 0; i < n; i++ ) { o += d[b[i] >> 4]; o += d[b[i] & 15]; }
	return o;
}

struct Node {
	EVP_PKEY *priv;
	std::string seedHex, pubHex;
	Node( unsigned char fill )
	{
		unsigned char seed[32], pub[32];
		memset( seed, fill, 32 );
		priv = EVP_PKEY_new_raw_private_key( EVP_PKEY_ED25519, nullptr, seed, 32 );
		size_t n = 32;
		EVP_PKEY_get_raw_public_key( priv, pub, &n );
		seedHex = hex( seed, 32 );
		pubHex = hex( pub, 32 );
	}
	std::string sign( const std::string &msg ) const
	{
		EVP_MD_CTX *c = EVP_MD_CTX_new();
		unsigned char sig[64];
		size_t n = 64;
		EVP_DigestSignInit( c, nullptr, nullptr, nullptr, priv );
		EVP_DigestSign( c, sig, &n, (const unsigned char *)msg.data(), msg.size() );
		EVP_MD_CTX_free( c );
		return hex( sig, 64 );
	}
};

static int g_fail = 0;
static int g_sock = -1;
static sockaddr_in g_to;
static unsigned g_seq = 1000;

static void sendRaw( const std::string &d ) { sendto( g_sock, d.data(), d.size(), 0, (sockaddr *)&g_to, sizeof( g_to ) ); }

// canonical = "<ts> <seq> E <tag> <map>\nC <eseq>\t<name>\t<text>"
static std::string canon( const char *tag, const char *text, long long ts = 0 )
{
	if( !ts ) ts = (long long)time( nullptr );
	char h[200];
	snprintf( h, sizeof h, "%lld %u E %s testmap\nC %u\tplayer\t%s", ts, g_seq, tag, g_seq, text );
	g_seq++;
	return h;
}

// Did an event carrying `text` arrive within the window?
static bool arrived( const char *text )
{
	auto end = std::chrono::steady_clock::now() + std::chrono::milliseconds( 400 );
	bool got = false;
	while( std::chrono::steady_clock::now() < end ) {
		RS_MirrorRefresh();
		int t;
		while( ( t = RS_MirrorNextEvent() ) != 0 )
			if( t == 1 && strcmp( RS_MirrorEventText(), text ) == 0 ) got = true;
		if( got ) return true;
		std::this_thread::sleep_for( std::chrono::milliseconds( 10 ) );
	}
	return false;
}

// canonical with an explicit header seq/ts (the event seq stays fresh so the
// event-level dedup never masks what the header-level replay window decides)
static std::string canonSeq( const char *tag, const char *text, unsigned seq, long long ts )
{
	char h[200];
	snprintf( h, sizeof h, "%lld %u E %s testmap\nC %u\tplayer\t%s", ts, seq, tag, g_seq, text );
	g_seq++;
	return h;
}

// How many events carrying `text` arrive within the window?
static int arrivals( const char *text )
{
	auto end = std::chrono::steady_clock::now() + std::chrono::milliseconds( 400 );
	int n = 0;
	while( std::chrono::steady_clock::now() < end ) {
		RS_MirrorRefresh();
		int t;
		while( ( t = RS_MirrorNextEvent() ) != 0 )
			if( t == 1 && strcmp( RS_MirrorEventText(), text ) == 0 ) n++;
		std::this_thread::sleep_for( std::chrono::milliseconds( 10 ) );
	}
	return n;
}

static void expectCount( const char *what, int want, const char *text )
{
	int got = arrivals( text );
	printf( "%s %-58s (%d arrival(s), want %d)\n", got == want ? "ok  " : "FAIL", what, got, want );
	if( got != want ) g_fail++;
}

// Re-read the environment: the worker picks up a reconfigure within ~0.5s.
static void reconf( const char *secret, const char *peers )
{
	RS_MirrorConfigure( "HOST", secret, 46110, peers, "testmap" );
	std::this_thread::sleep_for( std::chrono::milliseconds( 600 ) );
}

static void expect( const char *what, bool want, const char *text )
{
	bool got = arrived( text );
	printf( "%s %-58s (%s)\n", got == want ? "ok  " : "FAIL", what, want ? "accepted" : "dropped" );
	if( got != want ) g_fail++;
}

int main()
{
	Node A( 0xA1 ), B( 0xB2 ), H( 0xC3 ), Evil( 0xEE );
	const int port = 46110;
	std::string keys = "AAA=" + A.pubHex + ",BBB=" + B.pubHex;
	setenv( "RS_MIRROR_SIGN_KEY", H.seedHex.c_str(), 1 );
	setenv( "RS_MIRROR_PEER_KEYS", keys.c_str(), 1 );
	unsetenv( "RS_MIRROR_ACCEPT_LEGACY" );
	RS_MirrorConfigure( "HOST", "sharedsecret", port, "127.0.0.1:9", "testmap" );
	std::this_thread::sleep_for( std::chrono::milliseconds( 600 ) );

	g_sock = socket( AF_INET, SOCK_DGRAM, 0 );
	memset( &g_to, 0, sizeof g_to );
	g_to.sin_family = AF_INET;
	g_to.sin_port = htons( port );
	inet_pton( AF_INET, "127.0.0.1", &g_to.sin_addr );

	std::string c;
	c = canon( "AAA", "from-a-signed" );
	sendRaw( "RSM2 " + A.sign( c ) + " " + c );
	expect( "AAA signed by AAA's own key", true, "from-a-signed" );

	c = canon( "BBB", "from-b-signed" );
	sendRaw( "RSM2 " + B.sign( c ) + " " + c );
	expect( "BBB signed by BBB's own key", true, "from-b-signed" );

	// The whole point: a compromised node cannot speak as another node.
	c = canon( "AAA", "b-forges-a" );
	sendRaw( "RSM2 " + B.sign( c ) + " " + c );
	expect( "BBB's key signing a datagram that claims to be AAA", false, "b-forges-a" );

	c = canon( "AAA", "stranger-forges-a" );
	sendRaw( "RSM2 " + Evil.sign( c ) + " " + c );
	expect( "a key nobody configured signing as AAA", false, "stranger-forges-a" );

	c = canon( "EVL", "unknown-tag" );
	sendRaw( "RSM2 " + Evil.sign( c ) + " " + c );
	expect( "a validly signed datagram from an unlisted tag", false, "unknown-tag" );

	c = canon( "AAA", "tamper-original" );
	std::string sig = A.sign( c );
	std::string t = c;
	t.replace( t.find( "tamper-original" ), 15, "tamper-changed!" );
	sendRaw( "RSM2 " + sig + " " + t );
	expect( "AAA's signature over a body edited in flight", false, "tamper-changed!" );

	// The shared-secret form no longer authenticates anyone once keys exist.
	c = canon( "AAA", "legacy-hmac" );
	sendRaw( "RSM1 00000000000000000000000000000000 " + c );
	expect( "RSM1 (shared secret / forged MAC) with keys configured", false, "legacy-hmac" );

	c = canon( "AAA", "old-replay", (long long)time( nullptr ) - 600 );
	sendRaw( "RSM2 " + A.sign( c ) + " " + c );
	expect( "a correctly signed datagram 10 minutes old", false, "old-replay" );

	c = canon( "AAA", "short-sig" );
	sendRaw( "RSM2 " + A.sign( c ).substr( 0, 100 ) + " " + c );
	expect( "truncated signature", false, "short-sig" );

	// Rolling-upgrade mode: the operator turns ACCEPT_LEGACY on, a valid shared-secret
	// datagram is heard again, but a forged one still is not.
	setenv( "RS_MIRROR_ACCEPT_LEGACY", "1", 1 );
	RS_MirrorConfigure( "HOST", "sharedsecret", port, "127.0.0.1:9", "testmap" );
	std::this_thread::sleep_for( std::chrono::milliseconds( 600 ) );
	{
		c = canon( "AAA", "legacy-valid" );
		unsigned char full[32];
		unsigned int fl = 32;
		HMAC( EVP_sha256(), "sharedsecret", 12, (const unsigned char *)c.data(), c.size(), full, &fl );
		sendRaw( "RSM1 " + hex( full, 16 ) + " " + c );
		expect( "ROLLOUT MODE: RSM1 with the right shared secret", true, "legacy-valid" );
		c = canon( "AAA", "legacy-forged" );
		sendRaw( "RSM1 " + hex( full, 16 ) + " " + c ); // MAC from a different message
		expect( "ROLLOUT MODE: RSM1 with a wrong MAC", false, "legacy-forged" );
	}

	// --- E3: per-tag anti-replay window on the header (ts, seq) ---------------
	unsetenv( "RS_MIRROR_ACCEPT_LEGACY" );
	reconf( "sharedsecret", "127.0.0.1:9" );
	{
		c = canon( "AAA", "replay-once" );
		std::string dg = "RSM2 " + A.sign( c ) + " " + c;
		sendRaw( dg );
		expect( "REPLAY: a fresh signed datagram", true, "replay-once" );
		sendRaw( dg ); // identical bytes
		expectCount( "REPLAY: the identical datagram again is dropped", 0, "replay-once" );

		long long now = (long long)time( nullptr );
		c = canonSeq( "AAA", "old-seq", g_seq - 200, now );
		sendRaw( "RSM2 " + A.sign( c ) + " " + c );
		expect( "REPLAY: a signed datagram 200 seqs behind, same ts", false, "old-seq" );

		// A sender restart re-randomises its seq: it shows as a much lower seq
		// with a NEWER ts, which resets the window. (Done last for AAA's tag.)
		c = canonSeq( "AAA", "restart-seq", 5, now + 5 );
		sendRaw( "RSM2 " + A.sign( c ) + " " + c );
		expect( "REPLAY: low seq but newer ts (sender restart)", true, "restart-seq" );
	}

	// --- E1 trigger A: keys + ACCEPT_LEGACY but EMPTY secret ------------------
	setenv( "RS_MIRROR_ACCEPT_LEGACY", "1", 1 );
	reconf( "", "127.0.0.1:9" );
	c = canon( "AAA", "legacy-no-secret" );
	sendRaw( "RSM1 - " + c );
	expect( "E1: keys + ACCEPT_LEGACY, empty secret, RSM1 \"-\"", false, "legacy-no-secret" );

	// --- E1 trigger B: keys set but unparseable -> fail closed ----------------
	unsetenv( "RS_MIRROR_ACCEPT_LEGACY" );
	setenv( "RS_MIRROR_PEER_KEYS", "AAA=nothex", 1 );
	reconf( "", "127.0.0.1:9" );
	c = canon( "AAA", "badkeys-unauth" );
	sendRaw( "RSM1 - " + c );
	expect( "E1: unusable peer keys, RSM1 \"-\"", false, "badkeys-unauth" );
	c = canon( "AAA", "badkeys-signed" );
	sendRaw( "RSM2 " + A.sign( c ) + " " + c );
	expect( "E1: unusable peer keys, properly signed RSM2", false, "badkeys-signed" );

	// --- INSECURE_LAN: the only way an unauthenticated datagram is heard -------
	unsetenv( "RS_MIRROR_SIGN_KEY" );
	unsetenv( "RS_MIRROR_PEER_KEYS" );
	unsetenv( "RS_MIRROR_INSECURE_LAN" );
	reconf( "", "127.0.0.1:9" );
	c = canon( "AAA", "lan-off" );
	sendRaw( "RSM1 - " + c );
	expect( "no keys, no secret, INSECURE_LAN unset: RSM1 \"-\"", false, "lan-off" );
	setenv( "RS_MIRROR_INSECURE_LAN", "1", 1 );
	reconf( "", "127.0.0.1:9" );
	c = canon( "AAA", "lan-on" );
	sendRaw( "RSM1 - " + c );
	expect( "INSECURE_LAN=1, source 127.0.0.1 is a peer", true, "lan-on" );
	unsetenv( "RS_MIRROR_INSECURE_LAN" );

	// --- E8: PEER_IP_FILTER drops non-peer source IPs before crypto -----------
	setenv( "RS_MIRROR_SIGN_KEY", H.seedHex.c_str(), 1 );
	setenv( "RS_MIRROR_PEER_KEYS", keys.c_str(), 1 );
	setenv( "RS_MIRROR_PEER_IP_FILTER", "1", 1 );
	reconf( "sharedsecret", "127.0.0.2:9" );
	c = canon( "AAA", "ipfilter-off-peer" );
	sendRaw( "RSM2 " + A.sign( c ) + " " + c );
	expect( "E8: filter on, sender 127.0.0.1 is not a peer", false, "ipfilter-off-peer" );
	reconf( "sharedsecret", "127.0.0.1:9" );
	c = canon( "AAA", "ipfilter-peer" );
	sendRaw( "RSM2 " + A.sign( c ) + " " + c );
	expect( "E8: filter on, sender 127.0.0.1 is a peer", true, "ipfilter-peer" );
	unsetenv( "RS_MIRROR_PEER_IP_FILTER" );
	reconf( "sharedsecret", "127.0.0.1:9" );

	printf( g_fail ? "\n%d FAILED\n" : "\nall mesh signature checks passed\n", g_fail );
	fflush( stdout );
	_exit( g_fail ? 1 : 0 ); // the worker thread is deliberately immortal
}
