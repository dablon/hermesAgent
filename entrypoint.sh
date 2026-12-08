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
# $HERMES_HOME/.env IS required, not optional. Measured on v1.0.0: the Telegram
# adapter resolves its bot token from that file when it reconnects, so a gateway
# that only carries the variables in its process environment connects at first
# and then goes `fatal / missing_credentials` on the next reconnect attempt.
# It is therefore written from the mounted /app/.env, sanitised by the guard in
# step 1b so a stale "allow all" can never come back with it.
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
# 1b. Telegram access control — fail closed.
#
# Finding F6: the live deployment ran with GATEWAY_ALLOW_ALL_USERS=true and an
# EMPTY TELEGRAM_ALLOWED_USERS, i.e. anyone who found the bot token could drive
# an agent holding an SSH key to OVH2. Compose interpolation cannot fix that on
# its own, because ${VAR:-default} takes the .env value when one is set — and a
# redeploy or a hand edit can put "true" straight back.
#
# So the gate is enforced here instead: an open gateway requires an explicit,
# deliberate opt-in that no .env can supply by accident.
# ---------------------------------------------------------------------------
if [ "${GATEWAY_ALLOW_ALL_USERS:-}" = "true" ] && [ "${HERMES_ALLOW_OPEN_GATEWAY:-}" != "yes" ]; then
  log "WARNING: .env sets GATEWAY_ALLOW_ALL_USERS=true. Refusing to run an open gateway."
  log "         Forcing GATEWAY_ALLOW_ALL_USERS=false and honouring TELEGRAM_ALLOWED_USERS."
  log "         To override deliberately, set HERMES_ALLOW_OPEN_GATEWAY=yes."
  export GATEWAY_ALLOW_ALL_USERS=false
fi
if [ -z "${TELEGRAM_ALLOWED_USERS:-}" ] && [ "${GATEWAY_ALLOW_ALL_USERS:-false}" != "true" ]; then
  log "WARNING: TELEGRAM_ALLOWED_USERS is empty and the gateway is closed."
  log "         Nobody will be able to talk to the bot. Set the allowed Telegram user IDs."
fi
export TELEGRAM_ALLOWED_USERS

# ---------------------------------------------------------------------------
# 1c. Materialise $HERMES_HOME/.env from the mounted one, with the enforced
#     access-control values applied (see 1b) so the file Hermes reads on a later
#     reconnect can never be more permissive than the running gateway.
#
#     Keys the file does not carry yet are appended, and CRLF/BOM are stripped
#     so a Windows-edited .env cannot produce "true\r".
# ---------------------------------------------------------------------------
if [ -f /app/.env ]; then
  TMP_ENV="$(mktemp)"
  sed -e 's/\r$//' -e 's/^\xef\xbb\xbf//' \
      -e "s|^GATEWAY_ALLOW_ALL_USERS=.*|GATEWAY_ALLOW_ALL_USERS=${GATEWAY_ALLOW_ALL_USERS}|" \
      -e "s|^TELEGRAM_ALLOWED_USERS=.*|TELEGRAM_ALLOWED_USERS=${TELEGRAM_ALLOWED_USERS}|" \
      /app/.env > "${TMP_ENV}"
  grep -q '^GATEWAY_ALLOW_ALL_USERS=' "${TMP_ENV}" || echo "GATEWAY_ALLOW_ALL_USERS=${GATEWAY_ALLOW_ALL_USERS}" >> "${TMP_ENV}"
  grep -q '^TELEGRAM_ALLOWED_USERS=' "${TMP_ENV}"  || echo "TELEGRAM_ALLOWED_USERS=${TELEGRAM_ALLOWED_USERS}"  >> "${TMP_ENV}"
  if [ ! -f "${HERMES_HOME}/.env" ] || ! cmp -s "${TMP_ENV}" "${HERMES_HOME}/.env"; then
    install -m 600 "${TMP_ENV}" "${HERMES_HOME}/.env"
    log "wrote ${HERMES_HOME}/.env (access-control keys enforced)"
  else
    log "${HERMES_HOME}/.env already in sync"
  fi
  rm -f "${TMP_ENV}"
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

# ---------------------------------------------------------------------------
# 2b. Merge the template into the live config.
#
# The naive approaches both lose: overwriting the file destroys what Hermes
# wrote into it (plugins, _default_plugins_installed), which sends the gateway
# back through its whole plugin bootstrap on every restart; skipping the file
# when it differs means an upgrade can never change the MCP servers at all.
# Measured on this deploy: a "keep it if it differs" rule silently left the
# broken github/git entries live because Hermes had touched the file.
#
# So the rule is per-key, not per-file:
#   - every key the template declares is authoritative  -> upgrades apply
#   - keys the template does not declare are preserved  -> Hermes' state survives
#   - _config_version never moves backwards             -> no re-migration
# Comments survive because the template is loaded round-trip.
# ---------------------------------------------------------------------------
merge_config() {
  "${HERMES_SRC}/venv/bin/python" - "$1" "$2" <<'PY'
import sys
from ruamel.yaml import YAML

tpl_path, tgt_path = sys.argv[1], sys.argv[2]
rt = YAML(typ="rt")
safe = YAML(typ="safe")

with open(tpl_path, encoding="utf-8") as fh:
    tpl = rt.load(fh)
if not isinstance(tpl, dict):
    sys.exit("template is not a mapping")

try:
    with open(tgt_path, encoding="utf-8") as fh:
        cur = safe.load(fh) or {}
except FileNotFoundError:
    cur = {}

if isinstance(cur, dict):
    for key, val in cur.items():
        if key not in tpl:
            tpl[key] = val           # preserve anything the template does not own

    tv, cv = tpl.get("_config_version"), cur.get("_config_version")
    if isinstance(tv, int) and isinstance(cv, int) and cv > tv:
        tpl["_config_version"] = cv  # never downgrade a migration

with open(tgt_path, "w", encoding="utf-8") as fh:
    rt.dump(tpl, fh)
PY
}

if [ -f "${CONFIG_TEMPLATE}" ]; then
  if [ -f "${CONFIG_TARGET}" ]; then
    if merge_config "${CONFIG_TEMPLATE}" "${CONFIG_TARGET}"; then
      log "merged ${CONFIG_TEMPLATE} into ${CONFIG_TARGET} (template keys win, Hermes keys preserved)"
    else
      log "ERROR: could not merge ${CONFIG_TARGET}; leaving it untouched"
    fi
  else
    install -m 600 "${CONFIG_TEMPLATE}" "${CONFIG_TARGET}"
    log "installed ${CONFIG_TARGET} from the template"
  fi
  printf '%s\n' "$(sha256sum "${CONFIG_TEMPLATE}" | cut -d' ' -f1)" > "${CONFIG_TARGET}.image-sha"

  # The template is only valid un-rendered if Hermes expands ${VAR} itself.
  # Verified on v1.0.0. If a future release drops that, fall back to rendering
  # here instead of handing ssh-mcp the literal string "${SSH_HOST}" (finding F4).
  if ! PROBE_VAR=1.2.3.4 "${HERMES_SRC}/venv/bin/python" - <<'PY' >/dev/null 2>&1
import sys
sys.path.insert(0, "/opt/hermes/hermes-agent")
from hermes_cli.config import _expand_env_vars
sys.exit(0 if _expand_env_vars({"a": ["${PROBE_VAR}"]}) == {"a": ["1.2.3.4"]} else 1)
PY
  then
    log "Hermes does not expand \${VAR} - rendering the merged config in place"
    TMP_CONFIG="$(mktemp)"
    if command -v envsubst >/dev/null 2>&1; then
      envsubst < "${CONFIG_TARGET}" > "${TMP_CONFIG}"
    else
      "${HERMES_SRC}/venv/bin/python" - "${CONFIG_TARGET}" > "${TMP_CONFIG}" <<'PY'
import os, re, sys
src = open(sys.argv[1], encoding="utf-8").read()
sys.stdout.write(re.sub(r"\$\{([A-Za-z_][A-Za-z0-9_]*)\}",
                        lambda m: os.environ.get(m.group(1), m.group(0)), src))
PY
    fi
    install -m 600 "${TMP_CONFIG}" "${CONFIG_TARGET}"
    rm -f "${TMP_CONFIG}"
  fi
elif [ -f "${CONFIG_TARGET}" ]; then
  log "no template found, using existing ${CONFIG_TARGET}"
fi

# ---------------------------------------------------------------------------
# 2b. Validate the config Hermes is about to read.
#
# A malformed config.yaml is not a hard failure in Hermes: it logs a warning and
# runs on DEFAULT settings, which silently means no MCP servers, no skill pack
# and no agent configuration. That is far worse than not starting, so it is
# checked here and shouted about in the log.
# ruamel is what Hermes parses with (the venv has no pyyaml).
# ---------------------------------------------------------------------------
if [ -f "${CONFIG_TARGET}" ]; then
  if ! "${HERMES_SRC}/venv/bin/python" - "${CONFIG_TARGET}" <<'PY' >/tmp/hermes-cfgcheck.err 2>&1
import sys
from ruamel.yaml import YAML
y = YAML(typ="safe")
with open(sys.argv[1], encoding="utf-8") as fh:
    data = y.load(fh)
if not isinstance(data, dict):
    print("config.yaml is not a mapping", file=sys.stderr)
    sys.exit(1)
PY
  then
    log "ERROR: ${CONFIG_TARGET} does not parse. Hermes will run on DEFAULT settings"
    log "       (no MCP servers, no skills) until this is fixed:"
    sed 's/^/           /' /tmp/hermes-cfgcheck.err | head -8
    log "       Fix the file, or delete it to have the template reinstalled."
  else
    log "config.yaml parses"
  fi
  rm -f /tmp/hermes-cfgcheck.err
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
