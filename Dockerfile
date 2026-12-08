# =============================================================================
# Hermes Agent — Telegram gateway image
#
# Layout — code and state are deliberately separated:
#
#   /opt/hermes/hermes-agent   code + venv    (image layer, replaced on rebuild)
#   /root/.hermes              runtime state  (volume: skills, sessions, memory)
#
# Why this matters: hermes_cli/banner.py states it outright —
#   "Prefers the running code's location: $HERMES_HOME/hermes-agent/ may be a
#    stale copy carried over by --clone-all."
# With the checkout inside the state volume, an image rebuild silently keeps
# running the OLD Hermes forever. The previous Dockerfile had exactly that bug:
# the image was rebuilt on 2026-09-15 and still ran the 2026-06-25 commit.
# =============================================================================

ARG PYTHON_VERSION=3.14
ARG GO_VERSION=1.24.1

FROM python:${PYTHON_VERSION}-slim

# Pinned versions. Everything below is exact — no @latest, no unpinned ranges.
# An image that rebuilds differently next month is not an image you can roll
# back to.
ARG HERMES_VERSION=1.0.0
ARG HERMES_TAG=v1.0.0
ARG NODE_VERSION=v24.23.0
ARG NODE_SHA256=2fc22187ff0f84142061112bb34fa8e1f5161172f0735b8aa98ba45917fa2369
ARG CLAUDE_CODE_VERSION=2.1.337
# The official github/github-mcp-server Go binary. Asset name carries no version
# (github-mcp-server_Linux_x86_64.tar.gz), so the tag plus this checksum is what
# pins the bytes.
ARG GITHUB_MCP_VERSION=v2.3.0
ARG GITHUB_MCP_SHA256=c420926e6a59bf29b18eb80c36f0f48fafb733c3c008bb1d487c294f4d3c6fd7
ARG MCP_FILESYSTEM_VERSION=2.4.2
ARG SSH_MCP_VERSION=2.31.1
ARG SUPERPOWERS_REPO=https://github.com/obra/superpowers.git
ARG SUPERPOWERS_REF=22f0b463e7a5e579904dd6211a520321035526f7
ARG GO_VERSION=1.24.1

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    HERMES_HOME=/root/.hermes \
    HERMES_RUNTIME_DIR=/opt/hermes

WORKDIR /opt/hermes

# -----------------------------------------------------------------------------
# System packages
#  - build-essential : node-gyp native builds AND cargo
#  - gettext-base    : provides envsubst, used to render config.yaml
#  - sshpass         : the vps-deploy skill depends on it
#  - openssh-client  : ssh-mcp + vm-cli
#  - ripgrep, ffmpeg : hermes' own postinstall expects both
#  - the X/GTK set   : Chromium's runtime libraries. Without them the browser
#                      and computer_use toolsets report "system dependency not
#                      met" and stay dead no matter what the config says.
#  - xvfb            : a virtual display, so computer_use has a screen to drive
#                      in a headless container
# -----------------------------------------------------------------------------
RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates curl wget gnupg git jq procps \
        build-essential pkg-config \
        gettext-base \
        openssh-client sshpass \
        ripgrep ffmpeg \
        tini xvfb \
        libnss3 libnspr4 libatk1.0-0 libatk-bridge2.0-0 libcups2 libdrm2 \
        libxkbcommon0 libxcomposite1 libxdamage1 libxfixes3 libxrandr2 \
        libgbm1 libasound2 libpangocairo-1.0-0 libpango-1.0-0 libcairo2 \
        libxshmfence1 libxext6 libx11-xcb1 \
    && rm -rf /var/lib/apt/lists/*

# -----------------------------------------------------------------------------
# Node.js 24
#
# Installed from the official tarball, NOT from a NodeSource apt repo.
#
# Why not NodeSource (the exact failure this replaces):
#   python:3.14-slim is Debian 13 (trixie). NodeSource publishes only a
#   `nodistro` suite for node_24.x, and its setup script exits 0 whether or
#   not the repo can actually be fetched. When that fetch fails (CDN hiccup,
#   GPG keyring not written), apt silently falls back to Debian's own
#   `nodejs` package -> 20.19.2+dfsg-1+deb13u3. Debian's nodejs only
#   *Suggests* npm, and this layer installs with --no-install-recommends, so
#   npm is never installed and the build dies with:
#       /bin/sh: 1: npm: not found          (exit 127)
#   Reproduced byte-for-byte; it is a silent fallback, not a loud failure.
#
# The official tarball has no distro matrix, bundles npm, and is pinned by
# sha256 — so a bad download fails loudly at the checksum instead of
# quietly installing the wrong Node.
# -----------------------------------------------------------------------------
RUN curl --retry 8 --retry-delay 3 --retry-all-errors --retry-connrefused -fsSL \
        "https://nodejs.org/dist/${NODE_VERSION}/node-${NODE_VERSION}-linux-x64.tar.xz" \
        -o /tmp/node.tar.xz \
    && echo "${NODE_SHA256}  /tmp/node.tar.xz" | sha256sum -c - \
    && tar -C /usr/local --strip-components=1 -xJf /tmp/node.tar.xz \
    && rm /tmp/node.tar.xz \
    && node --version \
    && npm --version

# -----------------------------------------------------------------------------
# npm tooling — all maintained, all pinned
#
#   @modelcontextprotocol/server-github is ARCHIVED ("no security
#   guarantees") and the npm package literally named `github-mcp-server` is
#   NOT GitHub's server — it is a third-party "Git Operations CLI" whose stdio
#   handshake answers `Unknown tool: github-mcp-server-mcp`. The real GitHub MCP
#   server is a Go binary; it is installed in its own layer below.
# -----------------------------------------------------------------------------
RUN npm install -g \
        "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" \
        "@modelcontextprotocol/server-filesystem@${MCP_FILESYSTEM_VERSION}" \
        "ssh-mcp@${SSH_MCP_VERSION}" \
    && npm cache clean --force

# -----------------------------------------------------------------------------
# GitHub MCP server — the OFFICIAL github/github-mcp-server Go binary.
#
# Verified against the deployed container: the npm package of the same name is a
# different project entirely and its MCP handshake fails with
# "Unknown tool: github-mcp-server-mcp".
#
# Pinned by tag AND checksum, and it deliberately lands in /usr/local/bin so it
# wins over any npm-installed binary of the same name on PATH.
# -----------------------------------------------------------------------------
RUN curl --retry 5 --retry-delay 3 --retry-all-errors -fsSL \
        "https://github.com/github/github-mcp-server/releases/download/${GITHUB_MCP_VERSION}/github-mcp-server_Linux_x86_64.tar.gz" \
        -o /tmp/ghmcp.tar.gz \
    && echo "${GITHUB_MCP_SHA256}  /tmp/ghmcp.tar.gz" | sha256sum -c - \
    && tar -xzf /tmp/ghmcp.tar.gz -C /tmp \
    && install -m 755 /tmp/github-mcp-server /usr/local/bin/github-mcp-server \
    && rm -rf /tmp/ghmcp.tar.gz /tmp/github-mcp-server /tmp/LICENSE /tmp/README.md \
    && github-mcp-server --help 2>&1 | head -3

# gh CLI — maintained, and what hermes v1.0.0's native `tools.github`
# integration drives for repository work.
RUN curl --retry 5 --retry-delay 3 --retry-all-errors -fsSL \
        https://cli.github.com/packages/githubcli-archive-keyring.gpg \
        -o /usr/share/keyrings/githubcli-archive-keyring.gpg \
    && chmod go+r /usr/share/keyrings/githubcli-archive-keyring.gpg \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
        > /etc/apt/sources.list.d/github-cli.list \
    && apt-get update \
    && apt-get install -y --no-install-recommends gh \
    && rm -rf /var/lib/apt/lists/* \
    && gh --version | head -1

# -----------------------------------------------------------------------------
# Go — needed to build vm-cli, which the vps-deploy workflow skill calls first
# -----------------------------------------------------------------------------
RUN curl --retry 8 --retry-delay 3 --retry-all-errors --retry-connrefused -fsSL \
        "https://go.dev/dl/go${GO_VERSION}.linux-amd64.tar.gz" -o /tmp/go.tar.gz \
    && tar -C /usr/local -xzf /tmp/go.tar.gz \
    && rm /tmp/go.tar.gz \
    && /usr/local/go/bin/go version
ENV PATH="/usr/local/go/bin:${PATH}"

# -----------------------------------------------------------------------------
# Hermes Agent — pinned to a release tag, checked out OUTSIDE the state volume.
#
# The ARG before the RUN is the cache-buster: changing HERMES_VERSION invalidates
# this layer. Without it, `git clone --depth 1` was cached forever and the image
# kept shipping months-old Hermes.
# -----------------------------------------------------------------------------
RUN git -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=30 \
        clone --depth 1 --branch "${HERMES_TAG}" \
        https://github.com/NousResearch/hermes-agent.git /opt/hermes/hermes-agent \
    && git -C /opt/hermes/hermes-agent rev-parse HEAD \
    && test -f /opt/hermes/hermes-agent/pyproject.toml

# -----------------------------------------------------------------------------
# Python environment
#
# Extras matter:
#   mcp        -> mcp==2.3.0 (the MCP client; the server side of the protocol)
#   telegram   -> python-telegram-bot[webhooks]==22.8
#   documents  -> PDF / Office / EPUB reading (replaces the ocr-and-documents gap)
#   doc-extract-> firecrawl-anydoc for document-to-markdown
#   ddgs       -> native DuckDuckGo search (replaces scripts/ddg_search.py)
#
# Python 3.14 is mandatory: ALL 48 core dependencies are marker-gated
# `python_version >= '3.14'`. On 3.13 they are not merely downgraded, they are
# absent, and the agent cannot run.
#
# `--override /tmp/hermes-override.txt` works around an upstream conflict in
# the v1.0.0 release: hermes-agent pins `Pillow==13.0.0` while its own
# `browser-harness==0.1.13` pins `pillow==12.3.0`. There is no version that
# satisfies both, so the resolution fails with:
#   "browser-harness==0.1.13 depends on pillow==12.3.0 and
#    hermes-agent==0.0.0 depends on pillow==13.0.0, we can conclude that
#    hermes-agent==0.0.0 and pillow==13.0.0 are incompatible"
# The override file forces the version browser-harness asks for, which is the
# only way to install the release at all. Pillow 12.3.0 ships cp314
# manylinux x86_64 wheels.
# NOTE: uv's --override takes a requirements FILE path, not an inline string.
# Remove the override once upstream fixes the pin.
# -----------------------------------------------------------------------------
RUN printf 'Pillow==12.3.0\n' > /tmp/hermes-override.txt \
    && curl --retry 8 --retry-delay 3 --retry-all-errors -fsSL https://astral.sh/uv/install.sh | sh \
    && /root/.local/bin/uv venv --clear /opt/hermes/hermes-agent/venv \
    && . /opt/hermes/hermes-agent/venv/bin/activate \
    && /root/.local/bin/uv pip install \
        --override /tmp/hermes-override.txt \
        -e "/opt/hermes/hermes-agent[mcp,telegram,documents,doc-extract,ddgs]" \
    && rm -f /tmp/hermes-override.txt \
    && /opt/hermes/hermes-agent/venv/bin/python -c "import sys; assert sys.version_info >= (3,14), sys.version" \
    && /opt/hermes/hermes-agent/venv/bin/python -c "import httpx, rich, pydantic, telegram, mcp; print('core deps OK')" \
    && /opt/hermes/hermes-agent/venv/bin/python -c "import PIL; print('pillow', PIL.__version__)"

# -----------------------------------------------------------------------------
# Chromium — for the `browser` and `computer_use` toolsets.
#
# The old image shipped the X/GTK libraries but no browser, so
# `hermes doctor` reported "system dependency not met" for both toolsets and
# they stayed dead.
#
# Hermes resolves the browser in this order (hermes_cli/browser_runtime.py):
#   1. browser.executable_path from the config
#   2. pm's own installed chromium
#   3. /etc/hermes/chromium-executable-path   <- the baked path the official
#                                                 image writes
#   4. a system `chromium` on PATH, but ONLY on targets pm does not build for
#
# So a Debian chromium alone is not enough on this target: step 4 is skipped
# because pm does publish chromium here. Writing the baked path file is what
# makes step 3 answer. The config pin (browser.executable_path) is set too,
# so the path is explicit in both places.
# -----------------------------------------------------------------------------
RUN apt-get update && apt-get install -y --no-install-recommends \
        chromium chromium-driver \
    && mkdir -p /etc/hermes \
    && echo "/usr/bin/chromium" > /etc/hermes/chromium-executable-path \
    && rm -rf /var/lib/apt/lists/* \
    && /usr/bin/chromium --version

# -----------------------------------------------------------------------------
# Complete the source install at BUILD time.
#
# On first run v1.0.0 prints "completing source-update dependencies..."
# and installs Python + Node dependencies for the checkout. Doing it here
# means the container's first boot is fast and the venv in the image is
# already complete. A fresh container would otherwise redo it every start,
# because the venv lives in the image layer, not in the volume.
# -----------------------------------------------------------------------------
RUN /opt/hermes/hermes-agent/venv/bin/hermes version 2>&1 | tail -8

# -----------------------------------------------------------------------------
# vm-cli — the user's own SSH wrapper, and the first thing the vps-deploy
# skill looks for. It used to be built by hand inside the running container,
# which means every image rebuild threw it away.
# -----------------------------------------------------------------------------
RUN git clone --depth 1 https://github.com/dablon/vm-cli.git /tmp/vm-cli \
    && cd /tmp/vm-cli \
    && /usr/local/go/bin/go build -o /usr/local/bin/vm-cli . \
    && rm -rf /tmp/vm-cli \
    && test -x /usr/local/bin/vm-cli \
    && (vm-cli --help 2>&1 | head -3 || true)

# -----------------------------------------------------------------------------
# Superpowers — the skill pack. 15 skills, each with a SKILL.md, which is
# exactly the shape hermes' skill loader expects.
#
# The old Dockerfile fetched these from nico-hermes/superpowers, which no
# longer exists (HTTP 404). Because the curl sat in an `&& ... || true`
# chain the failure was swallowed, the build reported success, and the skills
# were never installed. This one is pinned to a commit.
# -----------------------------------------------------------------------------
RUN git -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=30 \
        clone --depth 1 "${SUPERPOWERS_REPO}" /tmp/superpowers \
    && git -C /tmp/superpowers checkout --detach "${SUPERPOWERS_REF}" \
    && mkdir -p /opt/hermes-skills \
    && for d in /tmp/superpowers/skills/*/; do \
         name="$(basename "$d")"; \
         if [ -f "$d/SKILL.md" ]; then cp -r "$d" "/opt/hermes-skills/${name}"; fi; \
       done \
    && rm -rf /tmp/superpowers \
    && test "$(ls /opt/hermes-skills | wc -l)" -ge 10 \
    && echo "superpowers skills: $(ls /opt/hermes-skills | wc -l)"

# -----------------------------------------------------------------------------
# Runtime layout
# -----------------------------------------------------------------------------
ENV PATH="/opt/hermes/hermes-agent/venv/bin:/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin:/root/.local/bin:/root/bin:/usr/local/go/bin:${PATH}" \
    GOPATH=/root/go

# The state volume mounts over /root/.hermes. The hermes-agent checkout lives
# at /opt/hermes/hermes-agent, so the volume can never shadow it.
RUN mkdir -p /root/.hermes /root/.ssh /root/bin /root/.local/bin \
    && chmod 700 /root/.ssh \
    && chmod 777 /root/.hermes /root/.local/bin \
    && ln -sf /opt/hermes/hermes-agent/venv/bin/hermes /root/.local/bin/hermes

COPY SOUL.md /app/SOUL.md
COPY AGENTS.md /app/AGENTS.md
COPY entrypoint.sh /entrypoint.sh
RUN sed -i 's/\r$//' /entrypoint.sh && chmod +x /entrypoint.sh

# `hermes gateway` is the entrypoint's default target.
ENTRYPOINT ["/usr/bin/tini", "--", "/entrypoint.sh"]
CMD ["gateway"]
