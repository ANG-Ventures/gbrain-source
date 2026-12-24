**`claude-cli:sonnet` and `claude-cli:opus` now use the Claude CLI's own aliases instead of pinning the retired 5.5 models.**

### Fixed
- `claude-cli:sonnet` and `claude-cli:opus` were rewritten to `claude-sonnet-5-5` and `claude-opus-5-5` before the CLI ran. They now reach `claude --model` unchanged, so the CLI picks the current version. Cost caps still price them at the family's list rate.
