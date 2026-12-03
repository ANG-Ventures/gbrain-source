#!/bin/bash
# t85/v3.1/01-cap.sh: cap the rehearsal postgres container to the live gbrain-pg limits (2 CPUs, 14 GiB) before the window.
. "$(dirname "$0")/lib.sh"
DK update --cpus 2 --memory 15032385536 --memory-swap 15032385536 "$PG" >/dev/null
DK inspect "$PG" --format 'capped NanoCpus={{.HostConfig.NanoCpus}} Memory={{.HostConfig.Memory}} Shm={{.HostConfig.ShmSize}}'
q postgres -c "select 'settings', string_agg(name||'='||setting||coalesce(unit,''), ' ' order by name) from pg_settings where name in ('shared_buffers','maintenance_work_mem','max_parallel_maintenance_workers','max_wal_size','work_mem')"
