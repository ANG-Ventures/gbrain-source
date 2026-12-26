**`claude-cli:opus` and `claude-cli:sonnet` get the same output cap as the exact model ids.**

<!-- behavior-change: claude_cli_alias_output_cap -->

### Fixed
- With no output cap set, a call to `claude-cli:opus` or `claude-cli:sonnet` now allows 32,000 output tokens instead of 4,096, so thinking no longer uses up the answer's room. Cost caps reserve for the larger cap.

### Changed
- The search-mode cost matrix names Sonnet 5.6 and Opus 5.6. The prices are the same.
