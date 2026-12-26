---
kind: default
---
Calls to claude-cli:opus and claude-cli:sonnet now get the same output cap as the exact model ids: 32,000 tokens when none is set (was 4,096), so thinking no longer uses up the room for the answer. As with the exact ids, a call that asks for thinking off gets at least that cap too, since these models keep thinking. A run with a cost cap reserves for the larger cap, so a very low cost cap may now stop it earlier. The search-mode cost matrix now names Sonnet 5.6 and Opus 5.6; the prices are the same.
