**The nightly order hunt splits the same test files across five jobs to give slower jobs more time to finish.**

### Changed
- Each job reports its shard number and the total shard count. To replay an earlier run, use its original commit, seed and shard count.
