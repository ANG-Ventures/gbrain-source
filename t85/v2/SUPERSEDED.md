t85/v2 is SUPERSEDED by t85/v3 (card t_155ff341, rulings of 2026-12-02: owner msg 1577888114133827676, outside read
t_18fd7587 "do not run v2"). Do not run anything in this directory.

Removed here by those rulings (still readable at 794f8998, the reviewed scope):
  10-13 provenance SQL, 20-label-correct.sql, 21-stamp.ts, 40-verify.sql  - existed only to carry old vectors (ruling 1:
                                                                           no carry, full re-embed)
  81-rollback-replay.sh, 82-lift-drill.sh                                - "lossless rollback after the lift" (ruling 2:
                                                                           the lift is the point of no return)
  proposed/deploy-stack-maintenance-fence.patch + its test               - the standby marker (ruling 4: dropped)
RUNBOOK.md and RESULT.md below still describe v2 as it was reviewed; read t85/v3/RUNBOOK.md instead.
