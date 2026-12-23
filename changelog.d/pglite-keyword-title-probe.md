**Keyword search on a local PGLite brain is fast again when no page title starts with your words.**

### For contributors
- `search` with `match: "keyword"` on PGLite looks for a title match first and runs the title-prefix arm only when there is one: 50 ms to 20 ms a search on a 10,000-page brain. Results are unchanged, and Postgres is unchanged.
