**The skill-resolver hook lane logs a turn whose block was delivered as delivered, even when its session dedupe commit then runs past the deadline.**

### Fixed
- A hook-lane turn that wrote its skills block and then hit the lane deadline while committing the session's dedupe state was logged `outcome: timeout`, `code: skill_resolve_timeout`, so doctor counted it toward its "got no skills block" timeout warning although the harness had the block. The lane log now keeps the turn's outcome (`delivered`) and adds `code: skill_session_commit_timeout`; doctor counts the turn as delivered and lists the code with the recent errors. A deadline before the output is written is still `skill_resolve_timeout`.
