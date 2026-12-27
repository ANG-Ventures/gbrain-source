**The stress runner and nightly race hunt migrate one test database per run and clone it, instead of replaying every migration for each brain a test creates.**

### Changed
- `bun run test:stress --postgres` prepares one migrated database when its server is a disposable container of the CI job or of the run itself (any other server keeps the full replay); `isolatedPersistencePostgres` clones it and regenerates the clone's identity. Files, iterations and per-iteration databases are unchanged. `GBRAIN_STRESS_LEGACY_SETUP=1` restores the full replay.
