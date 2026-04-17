# Hermès Agent Docker Stack

## Quick Start

1. **Edit `.env`** - Add your MiniMax Token Plan API key:
   ```
   MINIMAX_API_KEY=your_actual_key_here
   ```

2. **Run in interactive mode:**
   ```bash
   docker-compose --profile interactive up
   ```

3. **Run gateway mode (for Telegram/Discord integrations):**
   ```bash
   docker-compose --profile gateway up
   ```

## Configuration

| Variable | Description | Required |
|----------|-------------|----------|
| `MINIMAX_API_KEY` | Your MiniMax Token Plan API key | Yes |
| `HERMES_MODEL` | Model to use (default: MiniMax-M2.7) | No |

## Profiles

- **interactive**: Runs `hermes` CLI in interactive mode
- **gateway**: Starts the messaging gateway for external integrations

## Manual Commands

```bash
# Doctor (verify installation)
docker-compose run hermes-agent hermes doctor

# Setup wizard
docker-compose run hermes-agent hermes setup

# Update agent
docker-compose run hermes-agent hermes update
```