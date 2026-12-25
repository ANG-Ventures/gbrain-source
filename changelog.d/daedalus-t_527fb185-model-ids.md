**The built-in Claude defaults are now Opus 5.6 and Sonnet 5.6.**

<!-- behavior-change: tier_defaults_claude_56 -->

### Changed
- The `opus` and `sonnet` aliases, the reasoning, deep and subagent tiers, the default chat model and `gbrain book-mirror` use `claude-opus-5-6` and `claude-sonnet-5-6` when nothing is configured. `gbrain doctor` names the current subagent default instead of a fixed id.
- The Hermes door test in CI runs on Claude Haiku 5.5.

### Fixed
- A call that asks for thinking off no longer sends Opus 5.6 or Sonnet 5.6 a thinking setting they refuse with a 400. They run at effort low with an output cap of at least 4,096 tokens, and the eval and take-grading judges treat them as always-thinking models.
