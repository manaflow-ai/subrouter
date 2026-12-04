#!/bin/sh
# Keep CI and build-fleet hosts off the router port (pf table <subrouter_ci_block> in anchor ai.manaflow.subrouter).
#
# Lawrence, 2026-12-03: "no LLM ever gets called (including evals etc) in CI/CD at ALL" and, for the router, "block
# CI runners at the subrouter" ... "but allow cmux-lawrence". The router ignores the client token, so any tailnet host
# could reach a model through it; this closes the router to the hosts that run CI:
#   - tags tag:ci, tag:fleet, tag:mac-mini-cluster, tag:chromium-builder;
#   - host names github-*, cmux-linux-pool-*, cmux-linux-scaler*, cmux-fleet-*, aws-m4pro-*, cmux-aws-*,
#     m4pro-N, mac-N, cmuxN, trunk-*, gh-exit-*, cmux-rust-builder-*, cmux-build-cache-*,
#     cmux-browser-chromium-builder*.
# This host's own addresses are never blocked, and neither are two personal machines that carry
# tag:mac-mini-cluster: hosts tagged tag:austin-admin, and austins-mac-mini (Austin's mini runs his Chief, not CI).
#
# A new address (a GitHub runner joins with a new one on each run) can open a connection before the next refresh, and
# pf keeps an open connection's state after the address enters the table. So the refresh runs every 15 s, and each
# address that enters the table has its open connections to this host killed once.
#
# Runs every 15 s (LaunchDaemon ai.manaflow.subrouter-ci-block). Every peer's addresses are kept, online or not, so
# a host that comes back is blocked before its first request. When the tailnet cannot be read, the table keeps its
# last contents: an empty answer never opens the router. Best effort: it always exits 0.
set -u

ANCHOR="ai.manaflow.subrouter"
FILE="/etc/pf.anchors/${ANCHOR}.ciblock"
TAILSCALE="${TAILSCALE:-/opt/homebrew/bin/tailscale}"
[ -x "${TAILSCALE}" ] || TAILSCALE="$(command -v tailscale 2>/dev/null || echo tailscale)"

log() { echo "subrouter-ci-block: $(date -u +%Y-%m-%dT%H:%M:%SZ) $*"; }

tmp="$(mktemp /tmp/subrouter-ci-block.XXXXXX)" || { log "mktemp failed"; exit 0; }
trap 'rm -f "${tmp}" "${tmp}.json"' EXIT

if ! "${TAILSCALE}" status --json >"${tmp}.json" 2>/dev/null; then
  log "tailscale status failed; table unchanged"
  exit 0
fi

if ! /usr/bin/python3 -I - "${tmp}.json" "${FILE}" >"${tmp}" <<'PY'; then
import json, re, sys

TAGS = {"tag:ci", "tag:fleet", "tag:mac-mini-cluster", "tag:chromium-builder"}
ALLOW_TAGS = {"tag:austin-admin"}
ALLOW_NAMES = {"austins-mac-mini"}
NAMES = re.compile(r"^(github-|cmux-linux-pool-|cmux-linux-scaler|cmux-fleet-|aws-m4pro-|cmux-aws-|m4pro-\d|mac-\d"
                   r"|cmux\d+$|trunk-|gh-exit-|cmux-rust-builder|cmux-build-cache|cmux-browser-chromium-builder)", re.I)
d = json.load(open(sys.argv[1]))
try:
    current = sum(1 for line in open(sys.argv[2]) if line.strip())
except OSError:
    current = 0
own = set(d.get("Self", {}).get("TailscaleIPs") or [])
out = set()
for p in (d.get("Peer") or {}).values():
    tags = set(p.get("Tags") or [])
    # The OS host name ("Austin's Mac mini") and the MagicDNS label (austins-mac-mini) can differ: check both.
    names = {(p.get("HostName") or "").lower(), (p.get("DNSName") or "").split(".")[0].lower()} - {""}
    if tags & ALLOW_TAGS or names & ALLOW_NAMES:
        continue
    if tags & TAGS or any(NAMES.match(n) for n in names):
        out |= set(p.get("TailscaleIPs") or [])
out -= own
# A partial tailnet answer must not shrink the table: fewer than 5 addresses, or under half of the current table,
# keeps the last table.
if len(out) < max(5, current // 2):
    sys.exit("too few hosts: %d (table has %d)" % (len(out), current))
print("\n".join(sorted(out)))
PY
  log "could not build the list; table unchanged"
  exit 0
fi

# The file can match while the live table does not (pf rules were reloaded, or an earlier replace failed): compare the
# live table's size too, and replace it whenever either differs.
live="$(pfctl -a "${ANCHOR}" -t subrouter_ci_block -T show 2>/dev/null | wc -l | tr -d ' ')"
want="$(wc -l <"${tmp}" | tr -d ' ')"
if cmp -s "${tmp}" "${FILE}" 2>/dev/null && [ "${live}" = "${want}" ]; then
  exit 0
fi
added="$(pfctl -a "${ANCHOR}" -t subrouter_ci_block -T show 2>/dev/null | tr -d ' ' | LC_ALL=C sort | LC_ALL=C comm -13 - "${tmp}")"
install -m 644 -o root -g wheel "${tmp}" "${FILE}" || { log "install failed"; exit 0; }
if pfctl -a "${ANCHOR}" -t subrouter_ci_block -T replace -f "${FILE}" >/dev/null 2>&1; then
  log "table set: $(wc -l <"${FILE}" | tr -d ' ') addresses"
  # Close the connections a new address opened before it was blocked. pfctl on macOS kills states by host pair, not
  # by port, so this drops all of that host's open connections to this host once; anything other than the router
  # reconnects, and the router port then refuses it. Only addresses new to the table are touched.
  own_ips="$("${TAILSCALE}" ip 2>/dev/null)"
  for ip in ${added}; do
    for own in ${own_ips}; do
      pfctl -k "${ip}" -k "${own}" >/dev/null 2>&1
    done
  done
  [ -n "${added}" ] && log "killed open connections from $(echo "${added}" | wc -l | tr -d ' ') new addresses"
else
  log "pfctl table replace failed (is the anchor loaded? subrouter-pf.sh loads it)"
fi
exit 0
