# Hermes Agent Telegram Bot Stack

## Quick Start

1. **Edit `.env`** with your API keys:
   ```env
   MINIMAX_API_KEY=your_token_plan_key
   TELEGRAM_BOT_TOKEN=your_telegram_bot_token
   TELEGRAM_ENABLED=true
   GATEWAY_ALLOW_ALL_USERS=true  # For testing; use TELEGRAM_ALLOWED_USERS for production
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

4. **Send a message to your Telegram bot** - it should respond!

## Commands

```bash
# Start the bot
docker-compose up -d hermes-telegram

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

If telegram shows `"state": "error"`, check:
1. Bot token is valid
2. Telegram bot has not been blocked by user
3. Network connectivity from container