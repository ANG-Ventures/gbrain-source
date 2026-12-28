**The nightly race hunt runs the Postgres half of a changed helper's importers.**

### Fixed

- A test file whose Postgres cases run through a `test/e2e` wrapper joined the race hunt as itself, which runs PGlite only, and its wrapper was never planned. The hunt now plans the wrapper.
