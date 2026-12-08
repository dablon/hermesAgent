#!/bin/bash
# =============================================================================
# Deploy the rebuilt Hermes Agent to OVH1.
#
# The image is built LOCALLY (Windows, 133 GB free) and streamed over SSH.
# OVH1 has ~8.8 GB free and the image is 5.15 GB, so an on-host build would
# risk filling the disk and taking Dokploy down with it.
#
# Usage: bash deploy-ovh1.sh <path-to-hermesAgent-repo>
# =============================================================================
set -euo pipefail

# Git Bash defaults to the "default" Docker context (unix:///var/run/docker.sock),
# which is NOT the Docker Desktop engine the image was built in. Pin it.
export DOCKER_CONTEXT="${DOCKER_CONTEXT:-desktop-linux}"
export DOCKER_HOST="${DOCKER_HOST:-npipe:////./pipe/dockerDesktopLinuxEngine}"

REPO="${1:?usage: deploy-ovh1.sh <repo-path>}"
HOST="nalcaraz@158.69.220.156"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/id_rsa}"
COMPOSE_DIR="/etc/dokploy/compose/hermes-agent-pzilyv/code"
PROJECT="hermes-agent-pzilyv"
IMAGE_LOCAL="hermes-agent:upgrade-test"
IMAGE_REMOTE="hermes-agent-pzilyv-hermes-telegram:latest"

log() { echo ""; echo "==> $*"; }

ssh_do() { ssh -o BatchMode=yes -o ConnectTimeout=20 -i "$SSH_KEY" "$HOST" "$@"; }

# ---------------------------------------------------------------------------
# 1. Sanity: the image exists locally
# ---------------------------------------------------------------------------
log "checking local image"
docker image inspect "$IMAGE_LOCAL" >/dev/null
docker image inspect "$IMAGE_LOCAL" --format 'size: {{.Size}} bytes'

# ---------------------------------------------------------------------------
# 2. Back up the live compose files (they live in a root-owned dir, so copy
#    the individual files into a sibling folder we CAN write)
# ---------------------------------------------------------------------------
log "backing up the live compose files"
ssh_do "mkdir -p '$COMPOSE_DIR/.bak-\$(date +%F-%H%M%S)' && \
         cp -a '$COMPOSE_DIR'/Dockerfile '$COMPOSE_DIR'/entrypoint.sh '$COMPOSE_DIR'/config.yaml \
               '$COMPOSE_DIR'/docker-compose.yml '$COMPOSE_DIR'/.env '$COMPOSE_DIR'/AGENTS.md \
               '$COMPOSE_DIR'/.bak-*/ 2>/dev/null; \
         cp -a '$COMPOSE_DIR'/.bak-* '$COMPOSE_DIR'/../ 2>/dev/null; \
         ls -d '$COMPOSE_DIR'/.bak-* 2>/dev/null | tail -1"

# ---------------------------------------------------------------------------
# 3. Stream the image to the host
# ---------------------------------------------------------------------------
log "streaming image to $HOST (5.15 GB, gzipped ~2 GB - this takes a while)"
docker save "$IMAGE_LOCAL" | gzip -1 | ssh_do 'gunzip -c | docker load'
log "image loaded"

# ---------------------------------------------------------------------------
# 4. Copy the working tree into the compose dir
#    (Dokploy re-clones this directory on its next deploy, so this is a
#     temporary overlay - the git repo is still the source of truth)
# ---------------------------------------------------------------------------
log "copying the working tree into $COMPOSE_DIR"
for f in Dockerfile entrypoint.sh config.yaml docker-compose.yml AGENTS.md SOUL.md .env.example; do
  scp -q -o BatchMode=yes -i "$SSH_KEY" "$REPO/$f" "$HOST:$COMPOSE_DIR/$f"
done
scp -q -o BatchMode=yes -i "$SSH_KEY" "$REPO/.dockerignore" "$HOST:$COMPOSE_DIR/.dockerignore" || true
ssh_do "chmod +x '$COMPOSE_DIR/entrypoint.sh'; chmod 644 '$COMPOSE_DIR/config.yaml' '$COMPOSE_DIR/docker-compose.yml'; \
         echo '--- compose dir:'; ls -la '$COMPOSE_DIR' | head -18"

# ---------------------------------------------------------------------------
# 5. Close the security hole in the .env
#    Compose interpolates ${VAR:-default} from the .env in the project
#    directory, so an explicit value in .env BEATS the default in the compose
#    file. The live .env still had GATEWAY_ALLOW_ALL_USERS=true.
# ---------------------------------------------------------------------------
log "tightening the telegram allowlist in .env"
ssh_do "cd '$COMPOSE_DIR' && \
         sed -i 's/^TELEGRAM_ALLOWED_USERS=.*/TELEGRAM_ALLOWED_USERS=680379077/' .env && \
         sed -i 's/^GATEWAY_ALLOW_ALL_USERS=.*/GATEWAY_ALLOW_ALL_USERS=false/' .env && \
         grep -E '^(TELEGRAM_ALLOWED_USERS|GATEWAY_ALLOW_ALL_USERS)=' .env"

# ---------------------------------------------------------------------------
# 6. Tag the image as the compose expects, then recreate the container
#    --no-build: the image is already there; a build would need 8 GB we do
#    not have.
# ---------------------------------------------------------------------------
log "tagging image as $IMAGE_REMOTE"
ssh_do "docker tag '$IMAGE_LOCAL' '$IMAGE_REMOTE'"

log "recreating the container"
ssh_do "cd '$COMPOSE_DIR' && docker compose -p '$PROJECT' -f ./docker-compose.yml up -d --no-build --remove-orphans"

# ---------------------------------------------------------------------------
# 7. Wait for the v1.0.0 first-run bootstrap (it builds the TUI + web UI and
#    installs default plugins; takes minutes on first boot)
# ---------------------------------------------------------------------------
log "waiting for the gateway to come up (v1.0.0 first-run bootstrap takes minutes)"
for i in $(seq 1 40); do
  ST=$(ssh_do "docker ps --filter name=hermes-telegram --format '{{.Status}}'" 2>/dev/null || echo "down")
  echo "   [$i] $ST"
  case "$ST" in *"Up"*) break ;; esac
  sleep 15
done

# ---------------------------------------------------------------------------
# 8. Verify
# ---------------------------------------------------------------------------
log "verifying"
ssh_do "
  echo '--- container:'; docker ps --filter name=hermes-telegram --format '{{.Names}} | {{.Status}}'
  echo '--- version:';  docker exec hermes-telegram hermes --version 2>&1 | head -2
  echo '--- startup log (tail):'; docker logs --tail 20 hermes-telegram 2>&1 | tail -20
  echo '--- disk:'; df -h / | tail -1
"

# ---------------------------------------------------------------------------
# 9. Reclaim the old image (the tag moved)
# ---------------------------------------------------------------------------
log "pruning the old image"
ssh_do "docker image prune -f 2>&1 | tail -3; docker images --format '{{.Repository}}:{{.Tag}} {{.Size}}' | grep -i hermes; df -h / | tail -1"

log "done"
