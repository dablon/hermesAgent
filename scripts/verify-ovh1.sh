#!/bin/bash
# =============================================================================
# Verify a Hermes Agent deployment.
#
# Every check maps to a finding from the 2026-12-08 deep check
# (.planning/deep-check-2026-12-08.md). Run it after ANY deploy: a container can
# report "Up (healthy)" while being completely hollow — which is exactly what the
# 2026-12-08 bad merge produced (no mounts, no MCP servers, open gateway).
#
# Usage:
#   bash scripts/verify-ovh1.sh                                  # on OVH1 itself
#   bash scripts/verify-ovh1.sh nalcaraz@158.69.220.156 [key]    # from a workstation
# =============================================================================
set -uo pipefail
HOST="${1:-}"
SSH_KEY="${2:-$HOME/.ssh/id_rsa}"
C=hermes-telegram
PASS=0; FAIL=0
ok()  { echo "  PASS  $*"; PASS=$((PASS+1)); }
bad() { echo "  FAIL  $*"; FAIL=$((FAIL+1)); }

# Run inside the agent container: directly when on the host, over ssh otherwise.
if [ -z "$HOST" ]; then
  run()      { docker exec "$C" sh -c "$1" 2>&1; }
  host_sh()  { sh -c "$1" 2>&1; }
else
  run()      { ssh -o BatchMode=yes -o ConnectTimeout=20 -o StrictHostKeyChecking=accept-new \
                 -i "$SSH_KEY" "$HOST" "docker exec $C sh -c '$1'" 2>&1; }
  host_sh()  { ssh -o BatchMode=yes -o ConnectTimeout=20 -o StrictHostKeyChecking=accept-new \
                 -i "$SSH_KEY" "$HOST" "$1" 2>&1; }
fi

echo "== 1. container is up and healthy =="
ST=$(host_sh "docker ps --filter name=$C --format '{{.Status}}'")
case "$ST" in *healthy*) ok "$ST";; *) bad "${ST:-not running}";; esac

echo "== 2. the four mounts survived the deploy (F1/F4/F5) =="
M=$(host_sh "docker inspect $C --format '{{range .Mounts}}{{.Source}} {{end}}'")
for want in hermes-data config.yaml .env id_rsa; do
  case "$M" in *"$want"*) ok "mounted: $want";; *) bad "MISSING mount: $want";; esac
done

echo "== 3. MCP servers are configured (F4) =="
N=$(run "cd /root/.hermes && hermes mcp list" | grep -c enabled)
[ "${N:-0}" -ge 6 ] && ok "$N MCP servers enabled" || bad "only ${N:-0} MCP servers enabled"

echo "== 4. no literal \${VAR} reaches a process argv (F4) =="
ARGS=$(run "cd /root/.hermes && hermes config get mcp_servers.ssh.args")
case "$ARGS" in *--host=142.*) ok "ssh host resolved to a real address";;
                 *'${SSH_HOST}'*) bad "\${SSH_HOST} reached argv un-expanded";;
                 *) bad "ssh host not resolved at all";; esac
case "$(run "ps -eo args" )" in *'--host=${SSH_HOST}'*) bad "a live process holds the literal placeholder";;
                               *) ok "no process carries an unexpanded placeholder";; esac

echo "== 5. the ssh key is a FILE, not a directory Docker invented (F5) =="
run "test -f /root/.ssh/id_rsa && echo FILE" | grep -q FILE \
  && ok "ssh key is a regular file" || bad "ssh key missing or a directory — fix SSH_KEY_SOURCE"
run "ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 -i /root/.ssh/id_rsa nalcaraz@142.44.247.203 hostname" \
  | grep -q vps- && ok "OVH2 reachable over ssh from the container" || bad "cannot ssh to OVH2 from the container"

echo "== 6. the superpowers pack is installed (F3) =="
# The table truncates names ("systematic-debugging" prints as "diagnosing-super…")
# and the last line is blank, so the summary is matched by its own marker and the
# skills themselves are checked on disk.
SUM=$(run "cd /root/.hermes && hermes skills list" | grep -E "hub-installed" | tail -1)
echo "$SUM" | grep -qE "\b15 local\b" && ok "$SUM" || bad "superpowers not counted as 15 local: ${SUM:-no summary line}"
MISSING=""
for s in brainstorming systematic-debugging verification-before-completion writing-plans executing-plans using-superpowers subagent-driven-development test-driven-development; do
  run "test -f /root/.hermes/skills/$s/SKILL.md" >/dev/null 2>&1 || MISSING="$MISSING $s"
done
[ -z "$MISSING" ] && ok "core superpowers present on disk" || bad "missing superpowers:$MISSING"

echo "== 7. the estate context is actually in the system prompt (F9) =="
CTX=$(run "cd /root/.hermes && hermes prompt-size" | grep 'context (' | grep -oE '[0-9][0-9,]* B' | head -1 | tr -d ' B,')
case "${CTX:-}" in ''|*[!0-9]*) bad "could not read the context tier";;
  *) [ "$CTX" -gt 1000 ] && ok "context tier = $CTX B" || bad "context tier = $CTX B (AGENTS.md is not loading)";; esac

echo "== 8. the gateway is not open to the world (F6) =="
GW=$(run "printenv GATEWAY_ALLOW_ALL_USERS")
[ "${GW:-unset}" = "false" ] && ok "GATEWAY_ALLOW_ALL_USERS=false" || bad "GATEWAY_ALLOW_ALL_USERS=${GW:-unset}"
AU=$(run "printenv TELEGRAM_ALLOWED_USERS")
[ -n "${AU:-}" ] && ok "TELEGRAM_ALLOWED_USERS set ($AU)" || bad "TELEGRAM_ALLOWED_USERS empty — nobody can talk to the bot"
GV=$(run "grep -oE '\"telegram\":\{\"state\":\"[a-z_]+\"' /root/.hermes/gateway_state.json")
case "$GV" in *connected*) ok "telegram connected";; *) bad "telegram state: ${GV:-unknown}";; esac

echo "== 9. credentials: present where Hermes needs them, not duplicated where they leak =="
run "test -f /root/.hermes/.env" && ok "\$HERMES_HOME/.env exists (required for telegram reconnects)" \
  || bad "\$HERMES_HOME/.env missing — telegram goes fatal missing_credentials on reconnect"
run "grep -q 'sk-[A-Za-z0-9]' /root/.hermes/config.yaml && echo LEAK" | grep -q LEAK \
  && bad "plaintext API key in the volume config.yaml" || ok "volume config.yaml holds placeholders only"

echo "== 10. browser + the official github MCP binary (F18) =="
run "/usr/bin/chromium --version" | grep -q Chromium && ok "chromium present" || bad "chromium missing"
GHF=$(run "head -c 4 \$(command -v github-mcp-server)")
case "$GHF" in *ELF*) ok "github-mcp-server is the official Go binary";;
                 *) bad "github-mcp-server is not the Go binary (npm impostor?)";; esac

echo "== 11. disk headroom (this host hit 96% during the upgrade) =="
D=$(host_sh "df / | awk 'NR==2{print \$5}'" | tr -dc '0-9')
[ -n "${D:-}" ] && { [ "$D" -lt 92 ] && ok "root disk at ${D}%" || bad "root disk at ${D}% — reclaim before the next deploy"; } \
  || bad "could not read disk usage"

echo
echo "== summary: $PASS passed, $FAIL failed =="
[ "$FAIL" -eq 0 ] || echo "Deployment is NOT verified."
exit "$FAIL"
