#!/usr/bin/env bash
# Every TCP pf rule in the macOS anchor that matches on `user` or `group` must
# also match `flags S/SA`, so pf takes its socket lookup on SYNs only.
#
# pf evaluates `user`/`group` by looking up the packet's socket, which takes the
# TCP pcbinfo lock from inside pf's rule walk. A rule with no flags does that
# for every packet of every process that reaches it (pf checks flags before
# user, so `flags S/SA` leaves one lookup per new connection). On macOS that
# per-packet lookup closes a kernel lock cycle with pf's own lock: every
# network call queues behind it, configd stops answering, and the userspace
# watchdog panics the host after 180 s. A `block` rule without flags is the
# worst case: it creates no state, so it is walked by every tailnet TCP packet.
#
# usage: bash deploy/macos/tests/pf-anchor-user-rules-test.sh [ANCHOR_FILE]
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
anchor="${1:-$here/../pf/ai.manaflow.subrouter}"

check() {  # prints each offending rule as FILE:LINE: RULE; returns 1 when any
  awk -v f="$1" '
    { line = $0; sub(/#.*/, "", line) }
    line ~ /(^|[[:space:]])(user|group)[[:space:]]/ && line ~ /proto[[:space:]]+(tcp|\{[^}]*tcp[^}]*\})/ \
      && line !~ /flags[[:space:]]+S\/SA/ { print f ":" NR ": " $0; bad = 1 }
    END { exit bad }' "$1"
}

# The check itself: it must catch a flagless rule and pass a flagged one.
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
printf 'block out quick proto tcp from any to 100.64.0.0/10 user _subrouter\n' >"$tmp/bad"
printf 'pass out quick proto { tcp udp } from any to 100.100.100.100 port 53 user _subrouter keep state\n' >"$tmp/bad2"
printf 'block out quick proto tcp from any to 100.64.0.0/10 user _subrouter flags S/SA\n# block out proto tcp user x\n' >"$tmp/good"
if check "$tmp/bad" >/dev/null; then echo "FAIL: the check passed a flagless user rule" >&2; exit 1; fi
if check "$tmp/bad2" >/dev/null; then echo "FAIL: the check passed a flagless tcp+udp user rule" >&2; exit 1; fi
check "$tmp/good" >/dev/null || { echo "FAIL: the check refused a flagged rule" >&2; exit 1; }

if ! out="$(check "$anchor")"; then
  echo "FAIL: TCP user/group rules without 'flags S/SA' (pf socket lookup on every packet):" >&2
  echo "$out" >&2
  exit 1
fi
echo "ok: every TCP user/group rule in $(basename "$anchor") matches flags S/SA"
