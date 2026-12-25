**The gbrain deploy stack's standby and swap config names the NAS's current addresses.**

### Fixed
- `deploy/stack`: the nas-fleet and studio host profiles, the swap drill and the runbooks still named the NAS's old
  192.168.1.x addresses, so `gbrainctl swap --to nas-fleet` could not reach the NAS. A test now fails when a rendered
  swap value names that retired subnet or the two profiles disagree on a host's address.
