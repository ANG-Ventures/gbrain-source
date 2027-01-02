**The Studio's next primary is nas-stores.**

### Changed
- `deploy/stack`: `hosts/studio.toml` `[standby]` names nas-stores instead of nas-fleet, so `gbrainctl swap --to nas-stores`
  passes its check and `swap --to nas-fleet` is refused. Takes effect when the Studio's checkout moves to this commit and
  `standby init --host studio` has run. No image change, no rendered value changes.
