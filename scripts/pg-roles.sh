#!/usr/bin/env bash
# pg-roles.sh - create least-privilege Postgres roles for the racesow services.
#
# WHY: every service connects as `racesow`, which the postgres image creates as
# SUPERUSER. One SQL injection / service compromise therefore reaches
# `COPY ... TO PROGRAM` (a shell in the DB container). This script creates
# NOSUPERUSER roles and the grants each service actually needs, so the compose
# files can be pointed at them one service at a time. It changes NOTHING about
# the running system until a service's *_DATABASE_URL is set (see below).
#
# Roles (a role is only touched when its password variable is set, OR when the
# role already exists - then only the grants are refreshed, password untouched):
#   racesow_web       PG_WEB_PASSWORD       web + web2 + seed-topscores. OWNS every
#                                           object in schema public so node-pg-migrate
#                                           (run by the web at startup) can ALTER them.
#   racesow_heatmaps  PG_HEATMAPS_PASSWORD  SELECT on map, race, map_block (web/heatmap.js)
#   racesow_backup    PG_BACKUP_PASSWORD    SELECT on the pg_dump allow-list in backup/backup.sh
#   racesow_mapgen    PG_MAPGEN_PASSWORD    SELECT/UPDATE on mapgen_job, UPDATE mapgen_quota
#                                           (tools/mapgen/worker.py)
# There is NO seed role: seed-topscores.js calls openDatabase(), which runs the
# migrations and rebuilds the aggregate tables, i.e. it needs the web role.
# Set SEED_DATABASE_URL to the same value as WEB_DATABASE_URL.
#
# `racesow` stays SUPERUSER (operator / break-glass; and the default until a
# service is switched).
#
# ROLLOUT ORDER (EU box, the only one with the DB):
#   1. Back up the DB first (e.g. run the db-backup sidecar's job, or
#      `docker compose exec -T postgres pg_dumpall -U racesow > backup.sql`).
#   2. Put the passwords in .env (long random values; avoid `@ : / ? # %` so
#      they can sit in a URL unescaped, e.g. `openssl rand -hex 24`):
#        PG_WEB_PASSWORD= PG_HEATMAPS_PASSWORD= PG_BACKUP_PASSWORD= PG_MAPGEN_PASSWORD=
#      The script reads them from its own environment; export them for the run:
#        set -a; . ./.env; set +a; scripts/pg-roles.sh
#   3. Run scripts/pg-roles.sh. It is idempotent: re-run any time.
#   4. Switch services ONE AT A TIME, least critical first, adding to .env:
#        BACKUP_DATABASE_URL=postgres://racesow_backup:<pw>@postgres:5432/racesow
#        HEATMAPS_DATABASE_URL=postgres://racesow_heatmaps:<pw>@postgres:5432/racesow
#        MAPGEN_DATABASE_URL=postgres://racesow_mapgen:<pw>@postgres:5432/racesow
#        WEB_DATABASE_URL=postgres://racesow_web:<pw>@postgres:5432/racesow  (web+web2)
#        SEED_DATABASE_URL=<same as WEB_DATABASE_URL>
#      then recreate just that service (web: scripts/rolling-deploy.sh, never a
#      plain `up -d`) and verify (backup: trigger a run and check the zip;
#      heatmaps: logs; web: boots, /api/health, a finish ingests, no
#      "permission denied" / "must be owner" in `docker compose logs`).
#      Do the web LAST.
#   5. Optional final step: once everything is switched, nothing else needs
#      the `racesow` URL; keep POSTGRES_PASSWORD for the container itself.
#
# ROLLBACK: remove (unset) that service's *_DATABASE_URL line from .env and
# recreate the service: it falls back to the superuser URL. The ownership
# transfer to racesow_web is harmless to the superuser, so nothing else needs
# undoing. To drop a role entirely: REASSIGN OWNED BY racesow_x TO racesow;
# DROP OWNED BY racesow_x; DROP ROLE racesow_x;
#
# AFTER MANUAL DDL: anything created as `racesow` (psql CREATE TABLE etc.) is
# owned by racesow and the web role cannot ALTER it. Re-run this script after
# manual DDL (ownership + grants are re-applied). Tables created by migrations
# run as racesow_web are owned by it automatically. New tables for the backup
# role: add them to BACKUP_TABLES below AND to TABLES in backup/backup.sh, then
# re-run; the backup role deliberately gets NO default privileges, so a future
# secret table can't leak into it.
#
# Overrides: PSQL="psql -h 127.0.0.1 -p 5491 -U racesow -d racesow" (test or
# remote use; PGPASSWORD for it). Default:
#   docker compose exec -T postgres psql -U racesow -d racesow
# Passwords travel only on psql's STDIN (never argv / ps) and are never echoed.
# Caveat: if the server sets log_statement=ddl/all, CREATE/ALTER ROLE ... PASSWORD
# is written to the postgres log; the stock config does not.
set -euo pipefail
cd "$(dirname "$0")/.."

PSQL="${PSQL:-docker compose exec -T postgres psql -U racesow -d racesow}"

# Keep in sync with TABLES in backup/backup.sh (without the public. prefix).
BACKUP_TABLES="config version map player canonical race checkpoint finish finish_checkpoint run_tally player_demo player_ghost player_saved_start sr_history map_weapon achievement player_achievement tournament tournament_map tournament_standing tournament_trophy tournament_auto_period site_setting server pgmigrations"

# role-name  password-var  (order matters: web first, others reference it)
ROLES="racesow_web:PG_WEB_PASSWORD racesow_heatmaps:PG_HEATMAPS_PASSWORD racesow_backup:PG_BACKUP_PASSWORD racesow_mapgen:PG_MAPGEN_PASSWORD"

# psql \set value with single quotes: escape backslash and single quote.
q() { local v=$1; v=${v//\\/\\\\}; v=${v//\'/\\\'}; printf '%s' "$v"; }

{
  printf '%s\n' '\set ON_ERROR_STOP on' '\set QUIET on' 'SET client_min_messages = warning;'

  for pair in $ROLES; do
    role=${pair%%:*}; var=${pair##*:}
    pw=${!var-}
    if [[ "$pw" == *$'\n'* ]]; then echo "pg-roles: $var contains a newline" >&2; exit 1; fi
    printf "\\\\set r '%s'\n" "$role"
    printf '%s\n' "SELECT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'r') AS ex \\gset"
    if [[ -n "$pw" ]]; then
      printf "\\\\set pw '%s'\n" "$(q "$pw")"
      printf '%s\n' \
        "SELECT format('CREATE ROLE %I LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD %L', :'r', :'pw') WHERE NOT :'ex'::boolean \\gexec" \
        "SELECT format('ALTER ROLE %I LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD %L', :'r', :'pw') WHERE :'ex'::boolean \\gexec" \
        '\unset pw'
      echo "pg-roles: $role: create/update with password from $var" >&2
    else
      printf '%s\n' "\\if :ex" "\\else" "\\echo 'pg-roles: SKIP $role (no $var set, role does not exist)'" "\\endif"
      echo "pg-roles: $role: $var unset (skipped unless the role already exists)" >&2
    fi
    # Re-assert the safe attributes on an existing role even if no password given.
    printf '%s\n' "SELECT format('ALTER ROLE %I NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS', :'r') WHERE :'ex'::boolean \\gexec"
    # Never a member of the file/program privilege roles.
    printf '%s\n' "SELECT format('REVOKE %I FROM %I', g.rolname, :'r') FROM pg_roles g WHERE :'ex'::boolean AND g.rolname IN ('pg_execute_server_program','pg_read_server_files','pg_write_server_files') AND pg_has_role(:'r', g.oid, 'MEMBER') \\gexec"
    # Per-role flag, re-read AFTER create so the sections below see it.
    shortvar=${role#racesow_}
    printf '%s\n' "SELECT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'r') AS has_$shortvar \\gset" ''
  done

  cat <<'SQL'
-- Nobody but the superuser creates objects in public (PG15+ default; explicit
-- here so an upgraded cluster is covered too).
REVOKE CREATE ON SCHEMA public FROM PUBLIC;

-- Every role may connect and see the schema.
SELECT format('GRANT CONNECT ON DATABASE %I TO %I', current_database(), r)
  FROM (VALUES ('racesow_web'),('racesow_heatmaps'),('racesow_backup'),('racesow_mapgen')) v(r)
  WHERE EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) \gexec
SELECT format('GRANT USAGE ON SCHEMA public TO %I', r)
  FROM (VALUES ('racesow_web'),('racesow_heatmaps'),('racesow_backup'),('racesow_mapgen')) v(r)
  WHERE EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) \gexec

-- ===== web: owns everything in public (migrations ALTER existing tables) =====
\if :has_web
GRANT CREATE ON SCHEMA public TO racesow_web;
DO $$
DECLARE o record;
BEGIN
  -- relations: tables, partitioned tables, views, matviews, foreign tables,
  -- standalone sequences. Skip extension members, sequences owned by a column
  -- (they follow their table) and relations already owned by the web role.
  FOR o IN
    SELECT c.oid, c.relkind, quote_ident(n.nspname) || '.' || quote_ident(c.relname) AS name
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE n.nspname = 'public'
       AND c.relkind IN ('r','p','v','m','f','S')
       AND pg_get_userbyid(c.relowner) <> 'racesow_web'
       AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.classid = 'pg_class'::regclass
                         AND d.objid = c.oid AND d.deptype IN ('e','a','i'))
     ORDER BY c.relkind = 'S', c.relname
  LOOP
    EXECUTE format('ALTER %s %s OWNER TO racesow_web',
      CASE o.relkind WHEN 'v' THEN 'VIEW' WHEN 'm' THEN 'MATERIALIZED VIEW'
                     WHEN 'S' THEN 'SEQUENCE' WHEN 'f' THEN 'FOREIGN TABLE' ELSE 'TABLE' END, o.name);
  END LOOP;
  -- functions / procedures / aggregates (not extension members, e.g. pg_trgm's)
  FOR o IN
    SELECT p.oid, p.oid::regprocedure::text AS name, p.prokind
      FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
     WHERE n.nspname = 'public' AND pg_get_userbyid(p.proowner) <> 'racesow_web'
       AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.classid = 'pg_proc'::regclass
                         AND d.objid = p.oid AND d.deptype = 'e')
  LOOP
    EXECUTE format('ALTER %s %s OWNER TO racesow_web',
      CASE o.prokind WHEN 'a' THEN 'AGGREGATE' ELSE 'ROUTINE' END, o.name);
  END LOOP;
  -- standalone types (enum/domain/range/multirange; not row types, not arrays)
  FOR o IN
    SELECT t.oid, format('%I.%I', n.nspname, t.typname) AS name
      FROM pg_type t JOIN pg_namespace n ON n.oid = t.typnamespace
     WHERE n.nspname = 'public' AND t.typtype IN ('e','d','r','m')
       AND pg_get_userbyid(t.typowner) <> 'racesow_web'
       AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.classid = 'pg_type'::regclass
                         AND d.objid = t.oid AND d.deptype = 'e')
  LOOP
    EXECUTE format('ALTER TYPE %s OWNER TO racesow_web', o.name);
  END LOOP;
END $$;
\endif

-- ===== heatmaps: web/heatmap.js reads map (name, id), race (map_id, created_at), map_block =====
\if :has_heatmaps
SELECT format('GRANT SELECT ON %s TO racesow_heatmaps', t)
  FROM unnest(ARRAY['map','race','map_block']) t WHERE to_regclass('public.' || t) IS NOT NULL \gexec
\endif

-- ===== backup: SELECT on the explicit pg_dump allow-list only (never admin_user,
--      admin_session, map_flag, map_block, server_log, censor_*, tournament_entrant) =====
\if :has_backup
SQL
  # shellcheck disable=SC2086
  printf "SELECT format('GRANT SELECT ON public.%%I TO racesow_backup', t) FROM unnest(string_to_array('%s', ' ')) t WHERE to_regclass('public.' || t) IS NOT NULL \\\\gexec\n" "$BACKUP_TABLES"
  cat <<'SQL'
-- pg_dump reads sequence state for the dumped tables' serial columns.
GRANT SELECT ON ALL SEQUENCES IN SCHEMA public TO racesow_backup;
\endif

-- ===== mapgen: tools/mapgen/worker.py claims/updates mapgen_job and refunds mapgen_quota =====
\if :has_mapgen
SELECT format('GRANT SELECT, UPDATE ON public.%I TO racesow_mapgen', t)
  FROM unnest(ARRAY['mapgen_job']) t WHERE to_regclass('public.' || t) IS NOT NULL \gexec
SELECT format('GRANT SELECT, UPDATE ON public.%I TO racesow_mapgen', t)
  FROM unnest(ARRAY['mapgen_quota']) t WHERE to_regclass('public.' || t) IS NOT NULL \gexec
\endif

-- ===== default privileges: new sequences made by a migration stay readable by
--      backup (pg_dump needs them). Tables are deliberately NOT defaulted. =====
\if :has_backup
ALTER DEFAULT PRIVILEGES FOR ROLE racesow IN SCHEMA public GRANT SELECT ON SEQUENCES TO racesow_backup;
\if :has_web
ALTER DEFAULT PRIVILEGES FOR ROLE racesow_web IN SCHEMA public GRANT SELECT ON SEQUENCES TO racesow_backup;
\endif
\endif
-- Tables the web (re)creates at runtime (UNLOGGED aggregates best/standings/map_index)
-- are owned by it; nobody else needs them.

-- ===== report =====
\set QUIET off
SELECT rolname, rolsuper, rolcreatedb, rolcreaterole, rolreplication,
       pg_has_role(rolname, 'pg_execute_server_program', 'MEMBER') AS prog,
       pg_has_role(rolname, 'pg_read_server_files', 'MEMBER') AS rfiles,
       pg_has_role(rolname, 'pg_write_server_files', 'MEMBER') AS wfiles
  FROM pg_roles WHERE rolname LIKE 'racesow%' ORDER BY rolname;
SQL
} | $PSQL -X -q
echo "pg-roles: done" >&2
