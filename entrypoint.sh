#!/bin/bash
# =============================================================================
# Hermes Agent container entrypoint
#
#   1. Load /app/.env into the environment (never override a real env var)
#   2. Render the config template -> $HERMES_HOME/config.yaml (envsubst)
#      Hermes only expands ${VAR} in config files it loads itself. On v0.17 the
#      MCP server args were NOT expanded: ssh-mcp was literally started with
#      the string "${SSH_HOST}". Rendering here is version-proof.
#   3. Point $HERMES_HOME/hermes-agent at the image's checkout, so the state
#      volume can never shadow the code with a stale copy
#   4. Fix SSH key permissions (bind mounts do not preserve 0600)
#   5. Sync skills: upstream bundled skills + the superpowers pack
#      The volume owns $HERMES_HOME, so skills must be synced on every start
#      or an upgrade never refreshes them
#   6. Seed AGENTS.md / SOUL.md context if the volume has none
#   7. exec the requested hermes command
# =============================================================================
set -euo pipefail

HERMES_HOME="${HERMES_HOME:-/root/.hermes}"
HERMES_SRC="${HERMES_SRC:-/opt/hermes/hermes-agent}"
CONFIG_TEMPLATE="${HERMES_CONFIG_TEMPLATE:-/etc/hermes/config.yaml.template}"
CONFIG_TARGET="${HERMES_HOME}/config.yaml"
SKILLS_DIR="${HERMES_HOME}/skills"
SKILL_PACK="${HERMES_SKILL_PACK:-/opt/hermes-skills}"

log() { echo "[hermes-entrypoint] $*"; }

# ---------------------------------------------------------------------------
# 0. Managed-file sync
#
# A config/context file that Hermes also writes must not be clobbered on every
# boot, or anything the agent persisted into it is lost at the next restart.
# So each managed file carries a marker holding the sha256 of the image version
# that was last installed. Three cases:
#
#   - no target yet            -> install it
#   - target matches the marker -> the image changed, user did not: update it
#   - target differs from marker -> hand-edited: keep it, say so, and install
#     the image version next to it as <file>.new so the change is not lost
#
# No marker means the file predates this scheme (the v0.17 volume). The repo is
# the source of truth for these files, so it is backed up and replaced once.
# ---------------------------------------------------------------------------
sync_managed() {
  local src="$1" dst="$2" label="$3" mode="${4:-600}"
  [ -f "$src" ] || return 0

  local srchash dsthash prevhash marker="${dst}.image-sha"
  srchash="$(sha256sum "$src" | cut -d' ' -f1)"

  if [ ! -e "$dst" ]; then
    install -m "$mode" "$src" "$dst"
    printf '%s\n' "$srchash" > "$marker"
    log "installed ${dst} (${label})"
    return 0
  fi

  dsthash="$(sha256sum "$dst" | cut -d' ' -f1)"
  if [ "$dsthash" = "$srchash" ]; then
    printf '%s\n' "$srchash" > "$marker"
    log "${dst} already current (${label})"
    return 0
  fi

  prevhash="$(cat "$marker" 2>/dev/null || printf '')"
  if [ -z "$prevhash" ]; then
    cp -a "$dst" "${dst}.pre-image.bak"
    install -m "$mode" "$src" "$dst"
    printf '%s\n' "$srchash" > "$marker"
    log "replaced ${dst} with the image version (${label}); previous copy kept at ${dst}.pre-image.bak"
  elif [ "$dsthash" = "$prevhash" ]; then
    install -m "$mode" "$src" "$dst"
    printf '%s\n' "$srchash" > "$marker"
    log "updated ${dst} from the image (${label})"
  else
    install -m "$mode" "$src" "${dst}.new"
    log "KEPT ${dst}: edited outside the image. Image version staged at ${dst}.new"
  fi
}

# ---------------------------------------------------------------------------
# 1. Environment
#
# The .env is parsed line by line, NOT sourced. Sourcing would let a value
# containing `$`, a backtick or `$(...)` expand or execute — and this file
# holds the bot token and the provider keys.
#
# It is NOT copied into HERMES_HOME either: HERMES_HOME is the persistent state
# volume, and a second plaintext copy of the bot token and API keys there would
# outlive every redeploy and be included in any volume backup. The keys live in
# the process environment (compose `environment:`) and in the read-only bind
# mount at /app/.env. Hermes reads $HERMES_HOME/.env only to populate vars that
# are not already in the environment, which is exactly what the export loop
# below achieves without writing a secret to disk.
# ---------------------------------------------------------------------------
if [ -f /app/.env ]; then
  mkdir -p "${HERMES_HOME}"
  while IFS= read -r line || [ -n "$line" ]; do
    # strip a UTF-8 BOM (some editors add one) and any CR
    line="${line#$'\xef\xbb\xbf'}"
    line="${line%$'\r'}"
    case "$line" in
      ''|'#'*) continue ;;
    esac
    key="${line%%=*}"
    val="${line#*=}"
    # only a sane identifier, and never overwrite a real env var
    case "$key" in
      [A-Za-z_]* ) ;;
      * ) continue ;;
    esac
    case "$key" in
      *[!A-Za-z0-9_]* ) continue ;;
    esac
    if [ -z "${!key:-}" ]; then
      export "$key=$val"
    fi
  done < /app/.env
  log "loaded /app/.env"
fi

# ---------------------------------------------------------------------------
# 2. Config
#
# Hermes v1.0.0 expands ${VAR} inside config values itself (hermes_cli/config.py
# _expand_env_vars; `hermes config get mcp_servers.ssh.args` returns the real
# host). So the template is installed UN-rendered on purpose: the API keys stay
# in the process environment and never land in the persistent state volume,
# where a volume backup would carry them in plaintext.
#
# The envsubst path is kept only as a fallback for a Hermes that does not expand
# (v0.17 started ssh-mcp with the literal string "${SSH_HOST}"). Whether to use
# it is decided by a probe below, not assumed.
# ---------------------------------------------------------------------------
mkdir -p "$(dirname "${CONFIG_TARGET}")"
if [ -f "${CONFIG_TEMPLATE}" ]; then
  if PROBE_VAR=1.2.3.4 "${HERMES_SRC}/venv/bin/python" - <<'PY' >/dev/null 2>&1
import os, sys
sys.path.insert(0, "/opt/hermes/hermes-agent")
from hermes_cli.config import _expand_env_vars
ok = _expand_env_vars({"a": ["--host=${PROBE_VAR}"]}) == {"a": ["--host=1.2.3.4"]}
sys.exit(0 if ok else 1)
PY
  then
    log "Hermes expands \${VAR} in config: installing the template un-rendered (keys stay out of the volume)"
    sync_managed "${CONFIG_TEMPLATE}" "${CONFIG_TARGET}" "config.yaml" 600
  else
    log "Hermes does NOT expand \${VAR}: rendering the template with envsubst"
    TMP_CONFIG="$(mktemp)"
    if command -v envsubst >/dev/null 2>&1; then
      envsubst < "${CONFIG_TEMPLATE}" > "${TMP_CONFIG}"
    else
      python3 - <<'PY' > "${TMP_CONFIG}"
import os, re, sys
src = open("/etc/hermes/config.yaml.template").read()
sys.stdout.write(re.sub(r"\$\{([A-Za-z_][A-Za-z0-9_]*)\}",
                       lambda m: os.environ.get(m.group(1), m.group(0)), src))
PY
    fi
    sync_managed "${TMP_CONFIG}" "${CONFIG_TARGET}" "config.yaml (rendered)" 600
    rm -f "${TMP_CONFIG}"
  fi
elif [ -f "${CONFIG_TARGET}" ]; then
  log "no template found, using existing ${CONFIG_TARGET}"
fi

# ---------------------------------------------------------------------------
# 3. Code vs state
#    The volume may carry a stale hermes-agent checkout (and its venv) from an
#    older image. The image's checkout is authoritative; link it in and drop
#    the stale copy so it cannot shadow the code.
# ---------------------------------------------------------------------------
if [ -d "${HERMES_SRC}" ] && [ ! -L "${HERMES_HOME}/hermes-agent" ]; then
  if [ -d "${HERMES_HOME}/hermes-agent" ]; then
    log "replacing stale ${HERMES_HOME}/hermes-agent with the image checkout"
    rm -rf "${HERMES_HOME}/hermes-agent"
  fi
  ln -s "${HERMES_SRC}" "${HERMES_HOME}/hermes-agent"
fi

# ---------------------------------------------------------------------------
# 4. SSH keys
#    The key is mounted read-only, so chmod may be refused — that is fine, the
#    mount already carries the host's 0600 mode. What matters is that it is a
#    FILE: Docker creates a directory when the host path does not exist, and
#    ssh then fails with "Load key ...: Is a directory".
# ---------------------------------------------------------------------------
if [ -f /root/.ssh/id_rsa ]; then
  chmod 600 /root/.ssh/id_rsa 2>/dev/null || log "ssh key is read-only (expected)"
  log "ssh key present"
elif [ -d /root/.ssh/id_rsa ]; then
  log "ERROR: /root/.ssh/id_rsa is a DIRECTORY, not a key file."
  log "       The host path in SSH_KEY_SOURCE does not exist, so Docker created"
  log "       a directory in its place. Fix SSH_KEY_SOURCE and redeploy."
elif [ ! -e /root/.ssh/id_rsa ]; then
  log "WARNING: no ssh key mounted at /root/.ssh/id_rsa - the ssh MCP server"
  log "         will not be able to authenticate."
fi
if [ -n "${SSH_KEY_PATH:-}" ] && [ -f "${SSH_KEY_PATH}" ] && [ "${SSH_KEY_PATH}" != "/root/.ssh/id_rsa" ]; then
  mkdir -p /home/app/.ssh
  install -m 600 "${SSH_KEY_PATH}" /home/app/.ssh/id_rsa
  chown -R app:app /home/app/.ssh 2>/dev/null || true
  log "staged ssh key at /home/app/.ssh/id_rsa"
fi

# ---------------------------------------------------------------------------
# 5. Skills sync
# ---------------------------------------------------------------------------
mkdir -p "${SKILLS_DIR}"
sync_skills() {
  local src="$1" label="$2"
  [ -d "$src" ] || return 0
  local n=0 d name
  for d in "$src"/*; do
    [ -d "$d" ] || continue
    name="$(basename "$d")"
    [ -f "$d/SKILL.md" ] || [ -f "$d/DESCRIPTION.md" ] || continue
    # Merge, do not skip: an existing category directory must still receive
    # the NEW skills added to it by an upgrade, while files the user edited
    # stay untouched (cp -n = no-clobber).
    if [ ! -e "${SKILLS_DIR}/${name}" ]; then
      cp -r "$d" "${SKILLS_DIR}/${name}"
      n=$((n + 1))
    else
      mkdir -p "${SKILLS_DIR}/${name}"
      cp -rn "$d/." "${SKILLS_DIR}/${name}/" 2>/dev/null || true
    fi
  done
  log "skills sync (${label}): ${n} new"
}
sync_skills "${HERMES_SRC}/skills" upstream
sync_skills "${SKILL_PACK}" superpowers

# ---------------------------------------------------------------------------
# 6. Context files (AGENTS.md = workflow, SOUL.md = identity)
#    Marker-managed: an upgrade pushes a new version, but edits Nicolas makes
#    inside the running agent are never silently destroyed.
# ---------------------------------------------------------------------------
for f in AGENTS.md SOUL.md; do
  sync_managed "/app/$f" "${HERMES_HOME}/$f" "$f" 644
done

# ---------------------------------------------------------------------------
# 7. gh CLI credentials
# ---------------------------------------------------------------------------
if [ -n "${GH_TOKEN:-}" ]; then
  mkdir -p /root/.config/gh
  printf 'github.com\n    oauth_token: %s\n' "${GH_TOKEN}" > /root/.config/gh/hosts.yml
  chmod 600 /root/.config/gh/hosts.yml
  log "gh credentials configured"
fi

mkdir -p /root/bin /tmp/hermes
chmod -R 777 /tmp/hermes 2>/dev/null || true

# ---------------------------------------------------------------------------
# 8. Exec
#
# Work from HERMES_HOME so Hermes finds AGENTS.md and SOUL.md. It loads them
# from the working directory: with the container's default CWD the context
# tier of the system prompt was 0 B, i.e. the agent had no estate context at
# all. From HERMES_HOME it carries ~6.4 KB of AGENTS.md.
# ---------------------------------------------------------------------------
cd "${HERMES_HOME}"

if [ "${1:-}" = "claude" ]; then
  shift
  CLAUDE_BIN="$(command -v claude || echo /usr/local/bin/claude)"
  exec "${CLAUDE_BIN}" "$@"
fi

HERMES_BIN="${HERMES_SRC}/venv/bin/hermes"
if [ ! -x "${HERMES_BIN}" ]; then
  HERMES_BIN="$(command -v hermes || true)"
fi
[ -n "${HERMES_BIN}" ] || { echo "[hermes-entrypoint] ERROR: hermes binary not found" >&2; exit 1; }

log "starting: ${HERMES_BIN} $*"
exec "${HERMES_BIN}" "$@"
