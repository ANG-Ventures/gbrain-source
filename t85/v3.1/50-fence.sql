-- t85/v3.1/50-fence.sql: the content-write fence for the v0.60 upgrade window. v3.1 has ONE layer: these triggers.
-- The application stays `gbrain` (OID 10, the bootstrap superuser and owner of every relation) for the whole window;
-- v3's role rename (53-window-role.sql, 54-window-grants.sql, gbrain_maint, gbrain_window) is gone. The window's risk is
-- an ACCIDENTAL write, and a trigger refuses it whoever the writer is, owner and superuser included:
--   INSERT/UPDATE/DELETE/MERGE/COPY -> a BEFORE ... FOR EACH STATEMENT trigger on every user relation of kind r or p, in
--                                    every user schema, partitions included (a zero-row statement is refused too)
--   TRUNCATE                         -> a BEFORE TRUNCATE trigger on the same relations
--   any DDL (CREATE/ALTER/DROP/GRANT/DISABLE TRIGGER/...) -> the ddl_command_start event trigger, so a table created
--                                    after the fence cannot be written either, and no trigger can be dropped or disabled
-- The operational allowlist below (public schema only) stays writable: the read path of serve/search writes there.
-- Two known limits, accepted by the operator (RUNBOOK v3.1 "The fence and its two limits"):
--   1. `SET session_replication_role = replica` (superuser only, which gbrain is) stops ordinary triggers firing in that
--      session, so a session that sets it can write. No fleet client sets it: checked in both builds' source and in the
--      live server's pg_stat_statements (RESULT.md section 2).
--   2. nextval is allowed: no trigger sees it. It is allocator state only: blue's sequences are copied nowhere after the
--      snapshot, and a rollback to blue keeps ids unique (a gap, never a reuse).
-- Usage:  select t85_fence_on('<card>');   select t85_fence_off();   select * from t85_fence_status();
-- Same SQL on blue (v0.48) and green (v0.60): table lists are read from the catalog at call time.
create or replace function t85_fence_reject() returns trigger language plpgsql as $$
begin
  raise exception using errcode = '55P03',
    message = format('gbrain maintenance fence (%s): %s on %I.%I refused, writes are paused for the v0.60 upgrade window',
                     coalesce(current_setting('gbrain.fence_card', true), '?'), tg_op, tg_table_schema, tg_table_name),
    hint = 'retry after the window; the brain repo files are imported by the first nightly sync after it';
end $$;

create or replace function t85_fence_ddl_reject() returns event_trigger language plpgsql as $$
begin
  raise exception using errcode = '55P03',
    message = format('gbrain maintenance fence (%s): DDL %s refused during the v0.60 upgrade window',
                     coalesce(current_setting('gbrain.fence_card', true), '?'), tg_tag);
end $$;

create or replace function t85_fence_allowlist() returns text[] language sql immutable as $$
  select array[
    -- written on the READ path of serve/search/think (losing the window's rows at cutover is accepted and declared)
    'mcp_request_log','mcp_spend_log','mcp_spend_reservations','search_telemetry','query_cache',
    'oauth_tokens','oauth_codes','access_tokens','session_context_state','context_volunteer_events',
    'chat_usage_log','budget_ledger','budget_reservations','gbrain_cycle_locks','subagent_rate_leases',
    'minion_lease_pressure_log','code_traversal_cache','conversation_parser_llm_cache','eval_capture_failures',
    'think_ab_results','take_grade_cache','eval_contradictions_cache',
    -- v0.60 operational tables (absent on v0.48; harmless there)
    'oauth_grant_audit','mcp_request_stage_log','search_query_log','request_budget_log',
    -- v0.60 `serve` registers itself here on its first tool call and EXITS (rc 1, "permission denied for table
    -- persistence_local_writers") when it cannot: found by the v3 rehearsal (W12), required for step 13
    'persistence_local_writers',
    -- v0.60 serve-sync's notifier lease (a refusal is only logged; allowlisted so the window does not spam it)
    'sync_notifier_leases',
    -- v0.60 OAuth refresh-token rotation (the HTTP server's token sweep and a client's refresh write it: without it a
    -- client whose access token expires in the window cannot read) and the read-audit log (written on reads)
    'oauth_refresh_rotations','access_read_log'
  ]::text[] $$;

-- every user relation the fence covers: tables and partitioned tables, partitions included, in every user schema;
-- the allowlist applies to public only (a table of that name in another schema is fenced)
create or replace function t85_fence_targets() returns table(nsp name, rel name) language sql stable as $$
  select s.nspname, c.relname from pg_class c join pg_namespace s on s.oid = c.relnamespace
   where c.relkind in ('r','p') and s.nspname not in ('pg_catalog','information_schema') and s.nspname !~ '^pg_(toast|temp)'
     and not (s.nspname = 'public' and c.relname = any (t85_fence_allowlist()))
     and c.relname not like 't85\_%' order by 1, 2 $$;

create or replace function t85_fence_on(card text) returns int language plpgsql as $$
declare t record; n int := 0;
begin
  perform set_config('client_min_messages', 'warning', true);
  execute format('alter database %I set gbrain.fence_card = %L', current_database(), card);
  perform set_config('gbrain.fence_card', card, false);
  execute 'drop event trigger if exists t85_fence_ddl';
  for t in select * from t85_fence_targets() loop
    execute format('drop trigger if exists t85_maintenance_fence on %I.%I', t.nsp, t.rel);
    execute format('create trigger t85_maintenance_fence before insert or update or delete on %I.%I '
                   'for each statement execute function public.t85_fence_reject()', t.nsp, t.rel);
    execute format('drop trigger if exists t85_maintenance_fence_trunc on %I.%I', t.nsp, t.rel);
    execute format('create trigger t85_maintenance_fence_trunc before truncate on %I.%I '
                   'for each statement execute function public.t85_fence_reject()', t.nsp, t.rel);
    n := n + 1;
  end loop;
  -- last: from here every DDL in this database is refused (DROP EVENT TRIGGER itself is not an event-trigger command,
  -- so t85_fence_off can always remove it)
  execute 'create event trigger t85_fence_ddl on ddl_command_start execute function public.t85_fence_ddl_reject()';
  return n;
end $$;

create or replace function t85_fence_off() returns int language plpgsql as $$
declare t record; n int := 0;
begin
  perform set_config('client_min_messages', 'warning', true);
  execute 'drop event trigger if exists t85_fence_ddl';
  for t in select distinct s.nspname nsp, c.relname rel from pg_trigger g join pg_class c on c.oid = g.tgrelid
             join pg_namespace s on s.oid = c.relnamespace
            where g.tgname in ('t85_maintenance_fence','t85_maintenance_fence_trunc') loop
    execute format('drop trigger if exists t85_maintenance_fence on %I.%I', t.nsp, t.rel);
    execute format('drop trigger if exists t85_maintenance_fence_trunc on %I.%I', t.nsp, t.rel);
    n := n + 1;
  end loop;
  execute format('alter database %I reset gbrain.fence_card', current_database());
  return n;
end $$;

-- fenced = targets carrying both triggers; unfenced_targets must be 0; ddl_fence = the event trigger is enabled
create or replace function t85_fence_status() returns table(fenced bigint, unfenced_targets bigint, allowlisted bigint,
                                                             ddl_fence boolean) language sql stable as $$
  select count(*) filter (where f.ok), count(*) filter (where not f.ok),
         (select count(*) from pg_class c where c.relnamespace = 'public'::regnamespace and c.relkind in ('r','p')
             and c.relname = any (t85_fence_allowlist())),
         exists (select 1 from pg_event_trigger where evtname = 't85_fence_ddl' and evtenabled <> 'D')
    from (select (select count(*) from pg_trigger g where g.tgrelid = format('%I.%I', x.nsp, x.rel)::regclass
                    and g.tgname in ('t85_maintenance_fence','t85_maintenance_fence_trunc')) = 2 ok
            from t85_fence_targets() x) f $$;
