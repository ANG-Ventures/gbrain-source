#!/bin/bash
# t85/v3.1/02-setup-apps.sh: install the dependencies of the two builds copied into $D (app = gbrain-source 1e104270,
# PR #20 head = v0.60; app048 = 7969d968 = v0.48.2, today's pin). Network on (bun registry); no secret in the env.
. "$(dirname "$0")/lib.sh"
for a in "$APP" "$APP048"; do
  phase "bun install $a"; t0
  DK run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp -v "$a":/app -w /app "$BUNIMG" bun install --frozen-lockfile >"$D/logs/bun-install-$(basename "$a").log" 2>&1 || { echo "bun install rc=$? for $a"; tail -5 "$D/logs/bun-install-$(basename "$a").log"; }
  t1 "bun_install_$(basename "$a")"
done
