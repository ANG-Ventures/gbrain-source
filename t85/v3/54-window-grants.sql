-- t85/v3/54-window-grants.sql: what the window role (gbrain_window, named `gbrain` while the window is open) may do in
-- the CURRENT database. Run as the owner (OID 10) in each database the application reads during the window: blue at
-- step 3, green before cutover (step 10). Reads everything; writes ONLY the operational allowlist of 50-fence.sql
-- (the read path's request logs, OAuth/token mint, query cache, telemetry); USAGE only on those tables' own sequences.
-- No TRUNCATE, no CREATE anywhere (schema public grants PUBLIC only USAGE on live: read 2026-12-02), no ownership.
\set ON_ERROR_STOP on
grant connect, temporary on database :"DBNAME" to gbrain_window;
grant usage on schema public to gbrain_window;
grant select on all tables in schema public to gbrain_window;
grant select on all sequences in schema public to gbrain_window;
do $$
declare t record; s record; nt int := 0; ns int := 0;
begin
  for t in select c.oid, c.relname from pg_class c where c.relnamespace = 'public'::regnamespace and c.relkind in ('r','p')
              and c.relname = any (t85_fence_allowlist()) loop
    execute format('grant insert, update, delete on public.%I to gbrain_window', t.relname);
    nt := nt + 1;
    for s in select q.relname from pg_depend d join pg_class q on q.oid = d.objid
              where d.refobjid = t.oid and d.classid = 'pg_class'::regclass and q.relkind = 'S' and d.deptype in ('a','i') loop
      execute format('grant usage, update on sequence public.%I to gbrain_window', s.relname);
      ns := ns + 1;
    end loop;
  end loop;
  raise notice 'window grants: % allowlisted tables writable, % of their sequences usable', nt, ns;
end $$;
select 'window_role_privs', current_database(),
       (select count(*) from information_schema.role_table_grants where grantee = 'gbrain_window' and privilege_type = 'SELECT') sel,
       (select count(distinct table_name) from information_schema.role_table_grants where grantee = 'gbrain_window'
          and privilege_type in ('INSERT','UPDATE','DELETE')) write_tables,
       (select count(*) from information_schema.role_table_grants where grantee = 'gbrain_window' and privilege_type = 'TRUNCATE') trunc,
       (select count(*) filter (where case when c.relkind = 'S' then has_sequence_privilege('gbrain_window', c.oid, 'USAGE') else false end)
          from pg_class c) seq_usage;
