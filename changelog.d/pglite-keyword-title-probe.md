**Keyword search on a local PGLite brain is fast again.**

### For contributors
- `search` with `match: "keyword"` on PGLite looks for a title match first and runs the title-prefix arm only when there is one. Results are unchanged, and Postgres is unchanged.
- PGLite sessions cap each GIN index's pending list at 128 kB (the default is 4 MB), because every index search reads the whole list and PGLite has no autovacuum to empty it.
- Keyword reads on PGLite plan one statement form, the page join, instead of checking the size of the source and planning a second form it may pick. On a 10,000-page brain a search that matches nothing went from 45 to 29 ms, one that matches every page from 224 to 168 ms.
