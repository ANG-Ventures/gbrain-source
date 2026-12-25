**`claude-cli:sonnet` and `claude-cli:opus` now use the Claude CLI's own aliases instead of pinning the retired 5.5 models.**

### Fixed
- `claude-cli:sonnet` and `claude-cli:opus` were rewritten to `claude-sonnet-5-5` and `claude-opus-5-5` before the CLI ran. They now reach `claude --model` unchanged, so the CLI picks the current version. Cost caps price them at the list rate of Opus 5.6 and Sonnet 5.6, the models the CLI resolves them to, and `gbrain eval cross-modal` treats `claude-cli:opus` as Opus 5.6 when it removes duplicate judges.
- Added list prices for `anthropic:claude-opus-5-6` ($4 in / $20 out) and `anthropic:claude-sonnet-5-6` ($2 in / $10 out).
