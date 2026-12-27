**The nightly order hunt plans every E2E file exactly once.**

### Fixed
- Each of the four `order-hunt` shards shuffled the E2E files with its own seed, so about a third of the files never ran on a given night while others ran two to four times. All four now share one seed (the run id, or `order_seed` as given), also across midnight UTC and on a re-run.

### Changed
- The order hunt deals the 20 slowest E2E files first, so they spread over the shards. The order within a shard stays random.
