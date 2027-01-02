**The stores-guest runbook no longer deletes brain files that were copied before its step 4.**

### Fixed
- `deploy/stack/NAS-STORES.md`: step 4 accepts a brain directory that already holds the copied repository, and its rollback
  removes that directory only when step 4 made it and no files came in since. `tests/rehearse-nas-stores.sh` runs the
  runbook's command blocks in a throwaway container.
