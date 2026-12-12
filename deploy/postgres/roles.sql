-- Database roles, applied by scripts/deploy.sh on every deploy (idempotent) through the container's
-- Unix socket, as the bootstrap superuser (POSTGRES_USER). Nothing connects as that superuser over
-- the network (pg_hba.conf).
--
--   impostor_migrator  owns the database and every table: runs the migrations (DDL).
--   impostor_app       data only (SELECT, INSERT, UPDATE, DELETE): the API and the seed.
--
-- Passwords come as psql variables (-v migrator_password=... -v app_password=...).
\set ON_ERROR_STOP on

SELECT 'CREATE ROLE impostor_migrator'
WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'impostor_migrator')\gexec
SELECT 'CREATE ROLE impostor_app'
WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'impostor_app')\gexec

-- Every run also resets the attributes and the passwords: changing one in .env and deploying
-- applies it.
ALTER ROLE impostor_migrator WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION
  NOBYPASSRLS PASSWORD :'migrator_password';
ALTER ROLE impostor_app WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION
  NOBYPASSRLS PASSWORD :'app_password';

-- The database owner may create in the public schema (owned by pg_database_owner since
-- PostgreSQL 15); nobody else can.
SELECT format('ALTER DATABASE %I OWNER TO impostor_migrator', current_database())\gexec
SELECT format('REVOKE ALL ON DATABASE %I FROM PUBLIC', current_database())\gexec
SELECT format('GRANT CONNECT ON DATABASE %I TO impostor_app', current_database())\gexec

-- Tables created before these roles existed (by the superuser) move to the migrator. Their
-- identity sequences follow their table.
SELECT format('ALTER TABLE public.%I OWNER TO impostor_migrator', tablename)
FROM pg_tables
WHERE schemaname = 'public' AND tableowner <> 'impostor_migrator'\gexec

GRANT USAGE ON SCHEMA public TO impostor_app;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO impostor_app;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO impostor_app;

-- Tables the migrator creates later get the same grants.
ALTER DEFAULT PRIVILEGES FOR ROLE impostor_migrator IN SCHEMA public
  GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO impostor_app;
ALTER DEFAULT PRIVILEGES FOR ROLE impostor_migrator IN SCHEMA public
  GRANT USAGE, SELECT ON SEQUENCES TO impostor_app;

-- The migrator's bookkeeping is not the app's business.
SELECT format('REVOKE ALL ON public.%I FROM impostor_app', tablename)
FROM pg_tables
WHERE schemaname = 'public' AND tablename IN ('bun_migrations', 'bun_migration_locks')\gexec
