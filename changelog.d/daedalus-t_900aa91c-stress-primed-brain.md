**The stress runner and nightly race hunt migrate one test database per run and clone it, instead of replaying every migration for each brain a test creates.**

### Changed
- `bun run test:stress --postgres` prepares one migrated database; `isolatedPersistencePostgres` clones it and regenerates the clone's identity. Files, iterations and per-iteration databases are unchanged. `GBRAIN_STRESS_LEGACY_SETUP=1` restores the full replay.
