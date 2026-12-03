-- t85/v3.1/74-fence-drop.sql: last step on the serving DB once the fence is lifted for good: remove the fence functions
-- (the triggers and the DDL event trigger are already gone after t85_fence_off()) so the schema is fresh-install equal.
\set ON_ERROR_STOP on
select 'fence_triggers_left', count(*) from pg_trigger where tgname in ('t85_maintenance_fence','t85_maintenance_fence_trunc');
select 'fence_event_trigger_left', count(*) from pg_event_trigger where evtname = 't85_fence_ddl';
drop event trigger if exists t85_fence_ddl;
drop function if exists t85_fence_on(text), t85_fence_off(), t85_fence_status(), t85_fence_targets(), t85_fence_allowlist(),
  t85_fence_reject(), t85_fence_ddl_reject();
select 'fence_functions_left', count(*) from pg_proc where proname like 't85_fence%';
