-- Just enough of Supabase for the schema baseline to load on a plain
-- Postgres: the three API roles, auth.uid() and auth.users. Used only by
-- run-dedupe-tests.sh when it is pointed at a bare Postgres; a real local
-- Supabase (`supabase start`) already has all of this.
create extension if not exists pgcrypto;
do $$ begin
  if not exists (select 1 from pg_roles where rolname = 'anon') then create role anon nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then create role authenticated nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'service_role') then create role service_role nologin bypassrls; end if;
end $$;
create schema if not exists auth;
create table if not exists auth.users (id uuid primary key default gen_random_uuid(), email text);
create or replace function auth.uid() returns uuid language sql stable as $$
  select (nullif(current_setting('request.jwt.claims', true), '')::jsonb->>'sub')::uuid
$$;
grant usage on schema auth to anon, authenticated, service_role;
grant usage on schema public to anon, authenticated, service_role;
-- Supabase grants every new function in public to the API roles by default;
-- reproduce that so the migration's revokes are actually exercised.
alter default privileges in schema public grant execute on functions to anon, authenticated, service_role;
