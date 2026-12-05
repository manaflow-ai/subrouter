#!/usr/bin/env bash
# Static checks of the Subrouter pf anchor (deploy/macos/pf/ai.manaflow.subrouter).
#
# A `user` rule makes pf look up the packet's socket under pf's global lock. A
# rule with no TCP flags does that for every matching packet of every process,
# and on macOS 26.5 that lock order deadlocks the network stack until configd's
# watchdog panics the host. So every `user` rule must be TCP with flags S/SA.
# Runs on Linux: it reads the file, it never calls pfctl.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ANCHOR="${1:-$HERE/../pf/ai.manaflow.subrouter}"
failures=0

check() { # check <description> <condition-result>
  if [ "$2" -eq 0 ]; then
    printf 'ok   %s\n' "$1"
  else
    printf 'FAIL %s\n' "$1"
    failures=$((failures + 1))
  fi
}

# lint_anchor FILE: prints one line per `user` rule that would look up the
# socket of more than a SYN; exit 0 when there is none.
lint_anchor() {
  local bad=0 line rule
  while IFS= read -r line || [ -n "$line" ]; do
    rule="${line%%#*}"
    case "$rule" in
      *" user "*) ;;
      *) continue ;;
    esac
    case "$rule" in
      *udp*|*icmp*)
        echo "non-TCP user rule: $rule"; bad=1; continue ;;
    esac
    case "$rule" in
      *"proto tcp"*) ;;
      *) echo "user rule without proto tcp: $rule"; bad=1; continue ;;
    esac
    case "$rule" in
      *"flags S/SA"*) ;;
      *) echo "user rule without flags S/SA: $rule"; bad=1 ;;
    esac
  done <"$1"
  return "$bad"
}

[ -f "$ANCHOR" ]
check "anchor file exists" $?

out="$(lint_anchor "$ANCHOR")"
rc=$?
[ -z "$out" ] || printf '%s\n' "$out"
check "every user rule in the anchor is TCP with flags S/SA" "$rc"

grep -Eq '^block out quick proto tcp from any to 100\.64\.0\.0/10 +user _subrouter flags S/SA' "$ANCHOR"
check "router user still may not open IPv4 tailnet connections" $?
grep -Eq '^block out quick proto tcp from any to fd7a:115c:a1e0::/48 +user _subrouter flags S/SA' "$ANCHOR"
check "router user still may not open IPv6 tailnet connections" $?

# The linter must catch the rules this change replaced.
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
printf 'block out quick proto tcp from any to 100.64.0.0/10 user _subrouter\n' >"$TMP/noflags"
lint_anchor "$TMP/noflags" >/dev/null
[ $? -ne 0 ]
check "linter rejects a user block rule without flags" $?
printf 'pass out quick proto { tcp udp } from any to 100.100.100.100 port 53 user _subrouter keep state\n' >"$TMP/udp"
lint_anchor "$TMP/udp" >/dev/null
[ $? -ne 0 ]
check "linter rejects a UDP user rule" $?
printf '# block out quick proto tcp to any user _subrouter\npass in quick proto tcp from 127.0.0.0/8 to any port 31415 keep state\n' >"$TMP/ok"
lint_anchor "$TMP/ok" >/dev/null
check "linter ignores comments and rules without user" $?

if [ "$failures" -ne 0 ]; then
  echo "$failures check(s) failed"
  exit 1
fi
echo "all pf anchor checks passed"
