#!/bin/bash
# t85/v3.1/63-mint-token.sh: mint a rehearsal-only bearer token for MCP-over-HTTP probes, with the side's own
# `gbrain auth create`, as the application, on a database. access_tokens is on the fence's operational allowlist, so on
# a fenced database this is itself an allowlist probe. Token written 0600 to $D/sec/token-<side>, never printed.
# Usage: 63-mint-token.sh <db> <048|060>      (revoke: 63-mint-token.sh <db> <side> revoke)
. "$(dirname "$0")/lib.sh"
db=$1; side=$2; mode=${3:-create}
[ "$side" = 048 ] && export APP=$APP048
export AS=gbrain
mkdir -p "$D/sec"; chmod 700 "$D/sec"
name="t85-v31-probe-$side"
if [ "$mode" = revoke ]; then
  rc=0; app "$db" src/cli.ts auth revoke "$name" >/dev/null 2>&1 || rc=$?
  echo "v$side auth revoke rc=$rc"; rm -f "$D/sec/token-$side"; exit 0
fi
rc=0; out=$(app "$db" src/cli.ts auth create "$name" 2>&1) || rc=$?
tok=$(printf '%s\n' "$out" | awk '/^  [A-Za-z0-9_.-]{20,}$/ {print $1; exit}')
if [ $rc = 0 ] && [ -n "$tok" ]; then (umask 077; printf '%s' "$tok" >"$D/sec/token-$side"); echo "v$side auth create rc=0 token_saved yes (len ${#tok})"
else echo "v$side auth create rc=$rc token_saved NO: $(printf '%s' "$out" | grep -v -E '^  [A-Za-z0-9_.-]{20,}$' | grep -i -E 'error|denied|fence' | head -2 | cut -c1-200)"; fi
