#!/bin/sh
# Keep CI and build-fleet hosts off the router port (pf table <subrouter_ci_block> in anchor ai.manaflow.subrouter).
#
# Lawrence, 2026-12-03: "no LLM ever gets called (including evals etc) in CI/CD at ALL" and, for the router, "block
# CI runners at the subrouter" ... "but allow cmux-lawrence". The router ignores the client token, so any tailnet host
# could reach a model through it; this closes the router to the hosts that run CI:
#   - tags tag:ci, tag:fleet, tag:mac-mini-cluster, tag:chromium-builder;
#   - host names github-*, cmux-linux-pool-*, cmux-linux-scaler*, cmux-fleet-*, aws-m4pro-*, cmux-aws-*,
#     m4pro-N, mac-N, trunk-*, cmux-rust-builder-*, cmux-build-cache-*, cmux-browser-chromium-builder*.
# This host's own addresses are never blocked, and neither is a host tagged tag:austin-admin (an admin's machine that
# also carries tag:mac-mini-cluster).
#
# Runs every minute (LaunchDaemon ai.manaflow.subrouter-ci-block). Every peer's addresses are kept, online or not, so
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

if ! /usr/bin/python3 -I - "${tmp}.json" >"${tmp}" <<'PY'; then
import json, re, sys

TAGS = {"tag:ci", "tag:fleet", "tag:mac-mini-cluster", "tag:chromium-builder"}
ALLOW_TAGS = {"tag:austin-admin"}
NAMES = re.compile(r"^(github-|cmux-linux-pool-|cmux-linux-scaler|cmux-fleet-|aws-m4pro-|cmux-aws-|m4pro-\d|mac-\d"
                   r"|trunk-|cmux-rust-builder|cmux-build-cache|cmux-browser-chromium-builder)", re.I)
d = json.load(open(sys.argv[1]))
own = set(d.get("Self", {}).get("TailscaleIPs") or [])
out = set()
for p in (d.get("Peer") or {}).values():
    tags = set(p.get("Tags") or [])
    name = p.get("HostName") or ""
    if tags & ALLOW_TAGS:
        continue
    if tags & TAGS or NAMES.match(name):
        out |= set(p.get("TailscaleIPs") or [])
out -= own
if len(out) < 5:
    sys.exit("too few hosts: %d" % len(out))  # a partial answer; keep the last table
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
install -m 644 -o root -g wheel "${tmp}" "${FILE}" || { log "install failed"; exit 0; }
if pfctl -a "${ANCHOR}" -t subrouter_ci_block -T replace -f "${FILE}" >/dev/null 2>&1; then
  log "table set: $(wc -l <"${FILE}" | tr -d ' ') addresses"
else
  log "pfctl table replace failed (is the anchor loaded? subrouter-pf.sh loads it)"
fi
exit 0
