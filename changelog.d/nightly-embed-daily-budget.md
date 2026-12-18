**`gbrain maintain --embed-only` runs the embedding catch-up from upkeep's daily budget, and the stack's nightly import uses it instead of embedding inline.**

### Added
- `gbrain maintain --embed-only [--json]`: one embed step under the same lock, ledger (`maintenance.embed_spend`) and cap (`maintenance.embed_daily_usd`) as unattended upkeep. A run that reaches the cap stops with reason `daily_cap_reached`, leaves the rest stale, and reports the spend, what the cap still allows (`left_usd`) and the chunks left (`stale_chunks`). Exit 1 only when the step failed.

### Fixed
- deploy/stack nightly-sync imported with inline embedding, which no daily cap covered: on 2026-12-18 it embedded 49,048 book chunks (about 4.2 USD) while upkeep's cap read 1 USD. The import now runs with `--no-embed` and the job then runs `maintain --embed-only`; its EFFECT line carries `embed`, `embed_reason`, `embed_spent_today_usd`, `embed_cap_usd`, `embed_left_usd` and `embed_stale_chunks`.
