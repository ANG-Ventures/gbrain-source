**gbrain's containers on the NAS guests can reach the Claude relay, and the brain files have a copy command.**

### Added
- `deploy/stack/gbrain-brain-copy`: copies the brain files to another host and compares every path, size and time on both sides;
  exit 1 on any difference.

### Fixed
- `deploy/stack`: `door-relay` also carries 18810 to the containers, so `think` works on a promoted nas-fleet or nas-stores. The
  relay asks for no key, so that listener takes only docker's own addresses. A listener that ends restarts the relay.
