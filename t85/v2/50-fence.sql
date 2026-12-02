-- t85/v2/50-fence.sql: the content-write fence (step 5). Default-deny: every public base table gets a statement-level
-- BEFORE INSERT/UPDATE/DELETE/TRUNCATE trigger that raises, EXCEPT the operational tables the read path writes
-- (request logs, OAuth/token mint, query cache, telemetry, spend/budget ledgers, locks). A content write during the
-- window FAILS LOUDLY at the writer (an agent's put_page, a host `gbrain import`, a cron import) instead of landing on
-- blue after the snapshot and vanishing at cutover. Reads keep working.
-- Usage:  select t85_fence_on('<card>');   select t85_fence_off();   select * from t85_fence_status();
-- Same SQL on blue (v0.48) and green (v0.60): table lists are read from the catalog at call time.
create or replace function t85_fence_reject() returns trigger language plpgsql as $$
begin
  raise exception using errcode = '55P03',
    message = format('gbrain maintenance fence (%s): %s on %s refused, writes are paused for the v0.60 upgrade window',
                     coalesce(current_setting('gbrain.fence_card', true), '?'), tg_op, tg_table_name),
    hint = 'retry after the window; the brain repo files are imported by the next nightly sync';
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
    'oauth_grant_audit','mcp_request_stage_log','search_query_log','request_budget_log'
  ]::text[] $$;

create or replace function t85_fence_on(card text) returns int language plpgsql as $$
declare t record; n int := 0;
begin
  perform set_config('client_min_messages', 'warning', true);
  execute format('alter database %I set gbrain.fence_card = %L', current_database(), card);
  perform set_config('gbrain.fence_card', card, false);
  for t in select c.relname from pg_class c join pg_namespace s on s.oid = c.relnamespace
            where s.nspname = 'public' and c.relkind in ('r','p') and not c.relispartition
              and c.relname <> all (t85_fence_allowlist()) order by 1 loop
    execute format('drop trigger if exists t85_maintenance_fence on public.%I', t.relname);
    execute format('create trigger t85_maintenance_fence before insert or update or delete on public.%I '
                   'for each statement execute function t85_fence_reject()', t.relname);
    execute format('drop trigger if exists t85_maintenance_fence_trunc on public.%I', t.relname);
    execute format('create trigger t85_maintenance_fence_trunc before truncate on public.%I '
                   'for each statement execute function t85_fence_reject()', t.relname);
    n := n + 1;
  end loop;
  return n;
end $$;

create or replace function t85_fence_off() returns int language plpgsql as $$
declare t record; n int := 0;
begin
  perform set_config('client_min_messages', 'warning', true);
  for t in select distinct c.relname from pg_trigger g join pg_class c on c.oid = g.tgrelid
            where g.tgname in ('t85_maintenance_fence','t85_maintenance_fence_trunc') loop
    execute format('drop trigger if exists t85_maintenance_fence on public.%I', t.relname);
    execute format('drop trigger if exists t85_maintenance_fence_trunc on public.%I', t.relname);
    n := n + 1;
  end loop;
  execute format('alter database %I reset gbrain.fence_card', current_database());
  return n;
end $$;

create or replace function t85_fence_status() returns table(fenced_tables bigint, unfenced_tables bigint) language sql as $$
  select count(*) filter (where exists (select 1 from pg_trigger g where g.tgrelid = c.oid and g.tgname = 't85_maintenance_fence')),
         count(*) filter (where not exists (select 1 from pg_trigger g where g.tgrelid = c.oid and g.tgname = 't85_maintenance_fence'))
    from pg_class c join pg_namespace s on s.oid = c.relnamespace
   where s.nspname = 'public' and c.relkind in ('r','p') and not c.relispartition $$;
