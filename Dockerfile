FROM python:3.11-slim

WORKDIR /app

# Install curl and required dependencies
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
    && rm -rf /var/lib/apt/lists/*

# Clone hermes-agent repository
RUN git clone https://github.com/NousResearch/hermes-agent.git /root/.hermes/hermes-agent

# Install uv for package management
RUN curl -fsSL https://astral.sh/uv/install.sh | sh

# Set PATH
ENV PATH="/root/.local/bin:/root/.hermes/node/bin:/root/.hermes/hermes-agent:$PATH"

# Install Node.js (needed for browser tools)
RUN mkdir -p /root/.hermes/node && \
    curl -fsSL https://nodejs.org/dist/v22.22.2/node-v22.22.2-linux-x64.tar.xz | tar -xJ -C /root/.hermes/node/ --strip-components=1

# Create venv and install Python dependencies
RUN python3.11 -m venv /root/.hermes/hermes-agent/venv && \
    . /root/.hermes/hermes-agent/venv/bin/activate && \
    cd /root/.hermes/hermes-agent && \
    pip install -e .

# Install Node.js dependencies for browser tools
RUN . /root/.hermes/hermes-agent/venv/bin/activate && \
    cd /root/.hermes/hermes-agent && \
    npm install --prefix /root/.hermes/node_modules 2>/dev/null || true

# Install Telegram bot support
RUN . /root/.hermes/hermes-agent/venv/bin/activate && \
    pip install python-telegram-bot

# Install browser (Playwright)
RUN . /root/.hermes/hermes-agent/venv/bin/activate && \
    cd /root/.hermes/hermes-agent && \
    python -m playwright install chromium 2>/dev/null || true

# Copy skills
RUN mkdir -p /root/.hermes/skills && \
    cp -r /root/.hermes/hermes-agent/skills/* /root/.hermes/skills/ 2>/dev/null || true

# Create symlinks for venv binaries to shadow system binaries
RUN ln -sf /root/.hermes/hermes-agent/venv/bin/python3 /usr/local/bin/python3 && \
    ln -sf /root/.hermes/hermes-agent/venv/bin/python /usr/local/bin/python

# Copy entrypoint script that handles env file
RUN echo '#!/bin/bash\n\
if [ -f /app/.env ]; then\n\
    mkdir -p ~/.hermes\n\
    cp /app/.env ~/.hermes/.env\n\
fi\n\
exec /root/.hermes/hermes-agent/venv/bin/hermes "$@"' > /entrypoint.sh && chmod +x /entrypoint.sh

CMD ["/entrypoint.sh"]