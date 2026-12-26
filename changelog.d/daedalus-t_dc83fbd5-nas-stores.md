**The gbrain deploy stack has a host profile and a runbook for the stores guest on the NAS.**

### Added
- `deploy/stack`: `site/hosts/nas-stores.toml` makes the guest `nas-stores` a second warm standby of the Studio, under its
  own replication names, and `NAS-STORES.md` lists each operator step with its proof and rollback. Nothing starts until
  the operator runs it.
