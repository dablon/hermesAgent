# =============================================================================
# Hermes Agent - Production Dockerfile
# =============================================================================
# Build: docker build -t hermes-agent .
# Run:   docker compose up -d hermes-telegram

ARG model=MiniMax-M2.7
ARG base_url=https://api.minimax.io/anthropic
ARG timeout_ms=300000

FROM python:3.11-slim

WORKDIR /app

# -----------------------------------------------------------------------------
# System dependencies - all in one layer for caching
# -----------------------------------------------------------------------------
RUN apt-get update && apt-get install -y --no-install-recommends \
        curl \
        git \
        ripgrep \
        ffmpeg \
        gnupg \
        jq \
        xvfb \
        libnss3 \
        libnspr4 \
        libatk1.0-0 \
        libatk-bridge2.0-0 \
        libcups2 \
        libdrm2 \
        libxkbcommon0 \
        libxcomposite1 \
        libxdamage1 \
        libxfixes3 \
        libxrandr2 \
        libgbm1 \
        libasound2 \
        libpangocairo-1.0-0 \
        libpango-1.0-0 \
        libcairo2 \
        libxi6 \
        libxcursor1 \
        libxcursor-dev \
        libxi-dev \
        shared-mime-info \
        mime-support \
        hicolor-icon-theme \
        libgdk-pixbuf2.0-0 \
        libgdk-pixbuf2.0-dev \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

# -----------------------------------------------------------------------------
# Node.js 22 + npm global packages
# -----------------------------------------------------------------------------
RUN curl -fsSL https://deb.nodesource.com/setup_22.x | bash - \
    && apt-get install -y nodejs \
    && npm install -g @anthropic-ai/claude-code \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

# -----------------------------------------------------------------------------
# GitHub CLI
# -----------------------------------------------------------------------------
RUN curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
        -o /usr/share/keyrings/githubcli-archive-keyring.gpg \
    && chmod go+r /usr/share/keyrings/githubcli-archive-keyring.gpg \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
        | tee /etc/apt/sources.list.d/github-cli.list > /dev/null \
    && apt-get update \
    && apt-get install -y gh \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

# -----------------------------------------------------------------------------
# uv (Python package manager) + Python venv
# -----------------------------------------------------------------------------
RUN curl -fsSL https://astral.sh/uv/install.sh | sh
ENV PATH="/root/.local/bin:$PATH"

# Clone hermes-agent (shallow, for skills + core)
RUN git clone --depth 1 https://github.com/NousResearch/hermes-agent.git /root/.hermes/hermes-agent

# Create venv and install Python dependencies
RUN uv venv /root/.hermes/hermes-agent/venv \
    && . /root/.hermes/hermes-agent/venv/bin/activate \
    && uv pip install \
        /root/.hermes/hermes-agent \
        mcp \
        python-telegram-bot \
        anthropic \
        httpx \
        playwright \
        beautifulsoup4 \
        jinja2 \
        openpyxl \
        pymongo \
        mongomock \
        requests \
        pillow \
        python-dotenv \
        lxml \
        html2text \
        uvloop

# -----------------------------------------------------------------------------
# uvx (for ephemeral MCP servers like minimax-coding-plan-mcp)
# uvx comes with uv, just ensure it's accessible
# -----------------------------------------------------------------------------
ENV PATH="/root/.local/bin:$PATH"

# -----------------------------------------------------------------------------
# Skills setup
# -----------------------------------------------------------------------------
RUN mkdir -p /root/.hermes/skills /root/.claude/skills \
    && cp -r /root/.hermes/hermes-agent/skills/* /root/.hermes/skills/ 2>/dev/null || true \
    # GSD skill from nico-hermes superpowers
    && curl -fsSL https://raw.githubusercontent.com/nico-hermes/superpowers/main/skills/gsd \
           -o /root/.hermes/skills/gsd \
    && chmod +x /root/.hermes/skills/gsd

# -----------------------------------------------------------------------------
# Environment variables
# -----------------------------------------------------------------------------
ENV PATH="/usr/local/bin:/usr/bin:/bin:/root/.local/bin:/root/.hermes/hermes-agent:$PATH"
ENV npm_config_prefix=/root/.npm-global
ENV ANTHROPIC_BASE_URL=${base_url}
ENV ANTHROPIC_AUTH_TOKEN=${MINIMAX_API_KEY}
ENV API_TIMEOUT_MS=${timeout_ms}
ENV CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1
ENV ANTHROPIC_MODEL=${model}
ENV ANTHROPIC_SMALL_FAST_MODEL=${model}
ENV ANTHROPIC_DEFAULT_SONNET_MODEL=${model}
ENV ANTHROPIC_DEFAULT_OPUS_MODEL=${model}
ENV ANTHROPIC_DEFAULT_HAIKU_MODEL=${model}

# Hermes data directory
ENV HERMES_DATA_DIR=/root/.hermes

# -----------------------------------------------------------------------------
# Copy application files
# -----------------------------------------------------------------------------
COPY config.yaml /app/config.yaml
COPY .env.example /app/.env.example
COPY scripts/ /app/scripts/

# -----------------------------------------------------------------------------
# Entrypoint - loads .env into HERMES env, then runs hermes gateway
# -----------------------------------------------------------------------------
ENTRYPOINT ["/bin/bash", "-c", "\
if [ -f /app/.env ]; then \
    set -a && . /app/.env && set +a; \
fi && \
mkdir -p /root/.hermes && \
cp /app/config.yaml /root/.hermes/config.yaml 2>/dev/null || true && \
exec /root/.hermes/hermes-agent/venv/bin/hermes gateway \"$@\" \
"]

CMD []
