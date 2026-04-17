# Hermes Agent Telegram Bot Stack

## Quick Start

1. **Edit `.env`** with your API keys:
   ```env
   MINIMAX_API_KEY=your_token_plan_key
   TELEGRAM_BOT_TOKEN=your_telegram_bot_token
   TELEGRAM_ENABLED=true
   GATEWAY_ALLOW_ALL_USERS=true
   ```

2. **Start the bot:**
   ```bash
   docker-compose up -d hermes-telegram
   ```

3. **Check logs:**
   ```bash
   docker logs hermes-telegram
   docker exec hermes-telegram cat ~/.hermes/gateway_state.json
   ```

## MCP Servers (Tools)

The stack includes popular MCP servers for extended capabilities:

| MCP Server | Purpose | API Key Needed |
|------------|---------|----------------|
| `mcp-filesystem` | Local file operations | No |
| `mcp-brave-search` | Web search (free tier) | Brave API (free) |
| `mcp-fetch` | HTTP requests | No |
| `mcp-github` | GitHub operations | GitHub token |

### Brave Search (Web Search)

1. Get free API key: https://api.search.brave.com/
2. Add to `.env`:
   ```env
   BRAVE_SEARCH_API_KEY=your_brave_api_key
   ```

### GitHub MCP

1. Create token: https://github.com/settings/tokens
2. Add to `.env`:
   ```env
   GITHUB_TOKEN=ghp_xxxxx
   ```

### Start with MCPs:
```bash
docker-compose --profile mcp up -d
```

## Commands

```bash
# Start just the bot
docker-compose up -d hermes-telegram

# Start bot + MCP servers
docker-compose --profile mcp up -d hermes-telegram

# View logs
docker logs -f hermes-telegram

# Check gateway status
docker exec hermes-telegram cat ~/.hermes/gateway_state.json

# Stop
docker-compose down
```

## Production Security

For production, remove `GATEWAY_ALLOW_ALL_USERS=true` and set your Telegram user ID:

```env
TELEGRAM_ALLOWED_USERS=123456789
GATEWAY_ALLOW_ALL_USERS=false
```

To find your Telegram user ID: send a message to @userinfobot on Telegram.

## Gateway State

```json
{
  "state": "running",
  "platforms": {
    "telegram": {"state": "connected"}
  }
}
```