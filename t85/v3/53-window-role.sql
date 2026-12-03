-- t85/v3/53-window-role.sql: layer 1 of the write fence. The application logs in as `gbrain`, which is the cluster's
-- BOOTSTRAP superuser (OID 10): Postgres refuses to remove SUPERUSER from it ("The bootstrap user must have the
-- SUPERUSER attribute", reproduced on the rehearsal cluster and true on live: pg_roles oid 10 = gbrain). So the window
-- moves the NAME instead of the attribute: OID 10 is renamed gbrain_owner, and a new role takes the name `gbrain`:
--   LOGIN, NOSUPERUSER, NOCREATEDB, NOCREATEROLE, NOREPLICATION, BYPASSRLS (all 70 tables have RLS on with 0 policies:
--   a non-owner without it reads nothing), and OID 10's own SCRAM verifier (copied inside the server, never printed),
--   so every client's existing password works unchanged and nothing is re-rendered or restarted.
-- It owns nothing and is granted SELECT plus writes on the operational allowlist only (54-window-grants.sql), so the
-- application CANNOT write content, create a table, call nextval on a content sequence or set session_replication_role,
-- whatever the triggers do. SCRAM verifiers do not contain the role name, so renames keep every password valid (an MD5
-- password would be cleared by a rename: live has SCRAM only, read 2026-12-02).
-- Verbs (psql -v verb=...; run as gbrain_maint, a second superuser that exists only for the window, because Postgres
-- refuses to rename the session user):
--   create    make gbrain_window (fails if it exists)
--   swap_in   OID 10 -> gbrain_owner, gbrain_window -> gbrain; then cut OID 10's client sessions (they reconnect as the
--             restricted gbrain)
--   swap_out  gbrain -> gbrain_window (NOLOGIN), gbrain_owner -> gbrain; then cut gbrain_window's sessions (they
--             reconnect as OID 10)
--   status    who holds which name
\set ON_ERROR_STOP on
select :'verb' = 'create' as do_create, :'verb' = 'swap_in' as do_in, :'verb' = 'swap_out' as do_out \gset
\if :do_create
do $$ begin
  if exists (select 1 from pg_roles where rolname in ('gbrain_window','gbrain_owner')) then
    raise exception 'gbrain_window or gbrain_owner already exists: an earlier window was not closed (status first)';
  end if;
  execute format('create role gbrain_window login nosuperuser nocreatedb nocreaterole noreplication bypassrls password %L',
                 (select rolpassword from pg_authid where oid = 10));
end $$;
\endif
\if :do_in
do $$ begin
  if (select rolname from pg_roles where oid = 10) <> 'gbrain' then raise exception 'OID 10 is not named gbrain: not swapping'; end if;
  if not exists (select 1 from pg_roles where rolname = 'gbrain_window' and not rolsuper) then raise exception 'no gbrain_window'; end if;
end $$;
begin;
alter role gbrain rename to gbrain_owner;
alter role gbrain_window rename to gbrain;
commit;
select 'cut_owner_sessions', count(pg_terminate_backend(pid)) from pg_stat_activity
 where usesysid = 10 and backend_type = 'client backend' and pid <> pg_backend_pid();
\endif
\if :do_out
do $$ begin
  if (select rolname from pg_roles where oid = 10) <> 'gbrain_owner' then raise exception 'OID 10 is not named gbrain_owner: not swapping'; end if;
end $$;
begin;
alter role gbrain rename to gbrain_window;
alter role gbrain_window nologin;
alter role gbrain_owner rename to gbrain;
commit;
select 'cut_window_sessions', count(pg_terminate_backend(a.pid)) from pg_stat_activity a join pg_roles r on r.oid = a.usesysid
 where r.rolname = 'gbrain_window' and a.pid <> pg_backend_pid();
\endif
select 'roles', string_agg(format('%s:oid10=%s,super=%s,login=%s,bypassrls=%s', rolname, oid = 10, rolsuper, rolcanlogin, rolbypassrls),
                           ' ' order by rolname)
  from pg_roles where rolname in ('gbrain','gbrain_owner','gbrain_window','gbrain_maint');
