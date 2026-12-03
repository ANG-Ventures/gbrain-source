-- t85/v3/54-window-grants.sql: what the window role may do in the CURRENT database. The window role is the one
-- non-superuser, non-OID-10 role holding either name: gbrain_window before the swap, gbrain while the window is open
-- (resolved here, so the same file serves step 3, before the swap, and step 10, inside the window). Run as the owner
-- (OID 10) in each database the application reads during the window: blue at step 3, green at step 10. Reads
-- everything; writes ONLY the operational allowlist of 50-fence.sql (the read path's request logs, OAuth/token mint,
-- query cache, telemetry); USAGE only on those tables' own sequences. No TRUNCATE, no CREATE anywhere (schema public
-- grants PUBLIC only USAGE on live: read 2026-12-02), no ownership. GRANT is DDL: run it BEFORE t85_fence_on here.
\set ON_ERROR_STOP on
select rolname as win from pg_roles where rolname in ('gbrain_window','gbrain') and oid <> 10 and not rolsuper \gset
do $$
declare w text := (select rolname from pg_roles where rolname in ('gbrain_window','gbrain') and oid <> 10 and not rolsuper);
        t record; s record; nt int := 0; ns int := 0;
begin
  if w is null then raise exception 'no window role (gbrain_window, or gbrain while swapped in)'; end if;
  execute format('grant connect, temporary on database %I to %I', current_database(), w);
  execute format('grant usage on schema public to %I', w);
  execute format('grant select on all tables in schema public to %I', w);
  execute format('grant select on all sequences in schema public to %I', w);
  for t in select c.oid, c.relname from pg_class c where c.relnamespace = 'public'::regnamespace and c.relkind in ('r','p')
              and c.relname = any (t85_fence_allowlist()) loop
    execute format('grant insert, update, delete on public.%I to %I', t.relname, w);
    nt := nt + 1;
    for s in select q.relname from pg_depend d join pg_class q on q.oid = d.objid
              where d.refobjid = t.oid and d.classid = 'pg_class'::regclass and q.relkind = 'S' and d.deptype in ('a','i') loop
      execute format('grant usage, update on sequence public.%I to %I', s.relname, w);
      ns := ns + 1;
    end loop;
  end loop;
  raise notice 'window grants to %: % allowlisted tables writable, % of their sequences usable', w, nt, ns;
end $$;
select 'window_role_privs', current_database(), :'win',
       (select count(*) from information_schema.role_table_grants where grantee = :'win' and privilege_type = 'SELECT') sel,
       (select count(distinct table_name) from information_schema.role_table_grants where grantee = :'win'
          and privilege_type in ('INSERT','UPDATE','DELETE')) write_tables,
       (select count(*) from information_schema.role_table_grants where grantee = :'win' and privilege_type = 'TRUNCATE') trunc,
       (select count(*) filter (where case when c.relkind = 'S' then has_sequence_privilege(:'win', c.oid, 'USAGE') else false end)
          from pg_class c) seq_usage;
