FROM python:3.11-slim

WORKDIR /app

# Install system dependencies
RUN apt-get update && apt-get install -y \
    curl \
    git \
    xz-utils \
    ripgrep \
    ffmpeg \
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
    gnupg \
    && rm -rf /var/lib/apt/lists/*

# Install Node.js 22 and npm (for MCP servers)
RUN curl -fsSL https://deb.nodesource.com/setup_22.x | bash - && \
    apt-get install -y nodejs

# Clone hermes-agent repository
RUN git clone https://github.com/NousResearch/hermes-agent.git /root/.hermes/hermes-agent

# Install uv for package management
RUN curl -fsSL https://astral.sh/uv/install.sh | sh

# Set PATH
ENV PATH="/root/.local/bin:/root/.hermes/hermes-agent:/usr/local/bin:$PATH"
ENV npm_config_prefix=/root/.npm-global

# Create venv and install Python dependencies
RUN python3.11 -m venv /root/.hermes/hermes-agent/venv && \
    . /root/.hermes/hermes-agent/venv/bin/activate && \
    cd /root/.hermes/hermes-agent && \
    pip install -e .

# Install Telegram bot support and MCP
RUN . /root/.hermes/hermes-agent/venv/bin/activate && \
    pip install python-telegram-bot mcp

# Copy skills
RUN mkdir -p /root/.hermes/skills && \
    cp -r /root/.hermes/hermes-agent/skills/* /root/.hermes/skills/ 2>/dev/null || true

# Create symlinks for venv binaries
RUN ln -sf /root/.hermes/hermes-agent/venv/bin/python3 /usr/local/bin/python3 && \
    ln -sf /root/.hermes/hermes-agent/venv/bin/python /usr/local/bin/python

# Copy entrypoint script
RUN echo '#!/bin/bash\n\
if [ -f /app/.env ]; then\n\
    mkdir -p ~/.hermes\n\
    cp /app/.env ~/.hermes/.env\n\
fi\n\
exec /root/.hermes/hermes-agent/venv/bin/hermes "$@"' > /entrypoint.sh && chmod +x /entrypoint.sh

CMD ["/entrypoint.sh"]