-- Where the web app sends a server's rcon, apart from its public query address.
--
-- The connectionless `rcon <password> <cmd>` datagram is cleartext, and it is
-- replayable (no nonce), so it must never cross the public internet. The
-- query address (`address`) is public by design: the live poller and the
-- server list use it. rcon_address lets a remote game server be driven over
-- the WireGuard tunnel instead (e.g. 10.66.0.2:44400). NULL = fall back to
-- `address`, which is right for a server on the same box as the web app.

-- Up Migration
ALTER TABLE server ADD COLUMN IF NOT EXISTS rcon_address TEXT;

-- Down Migration
ALTER TABLE server DROP COLUMN IF EXISTS rcon_address;
