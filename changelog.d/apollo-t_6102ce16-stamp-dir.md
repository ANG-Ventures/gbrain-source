**The gbrain backup stamp has a folder of its own.**

### Changed
- `deploy/stack`: the studio, nas-fleet and nas-stores profiles bind `~/.hermes/state/gbrain-backup-stamps` as
  `/backup-stamps` instead of all of `~/.hermes/state/backup`, so the cron container no longer sees the other files
  in that folder. NAS-STORES.md step 4 makes the new folder. No image change.
