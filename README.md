# Hermes Agent — Telegram gateway

A self-hosted AI agent on Telegram, built on
[NousResearch/hermes-agent](https://github.com/NousResearch/hermes-agent),
deployed on **OVH1** through Dokploy.

```
Telegram  ──▶  hermes gateway  ──▶  model (MiniMax M2.7)
                                 ├──▶  MCP servers   (minimax, github, filesystem, ssh)
                                 ├──▶  skills        (upstream + superpowers)
                                 └──▶  state         (volume: skills, sessions, memory)
```

---

## Architecture

### Code and state are separate — this is the important bit

| Path | Lives in | Holds |
|---|---|---|
| `/opt/hermes/hermes-agent` | **image** | the Hermes checkout + its venv |
| `/root/.hermes` | **volume** (`hermes-data`) | skills, sessions, `state.db`, memory, `SOUL.md`, `AGENTS.md` |

Hermes' own source says why this matters (`hermes_cli/banner.py`):

> Prefers the running code's location: `$HERMES_HOME/hermes-agent/` may be a
> stale copy carried over by `--clone-all`.

With the checkout inside the state volume, **an image rebuild silently keeps
running the old Hermes forever**. That is not theoretical: the image was
rebuilt on 2026-09-15 and was still running the 2026-06-25 commit. The
checkout now lives in the image and the entrypoint replaces any stale copy in
the volume with a symlink.

### The container

| Piece | Path | Notes |
|---|---|---|
| Entrypoint | `entrypoint.sh` | renders the config, syncs skills, fixes key perms |
| Config | `config.yaml` → `/etc/hermes/config.yaml.template` | a **template**; rendered with `envsubst` into `$HERMES_HOME/config.yaml` |
| Context | `SOUL.md` (identity) + `AGENTS.md` (workflow) | seeded into `$HERMES_HOME` on first start |
| Skills | `/opt/hermes-skills` → `$HERMES_HOME/skills` | the superpowers pack, synced every start |
| SSH key | `${SSH_KEY_SOURCE}:/root/.ssh/id_rsa:ro` | **absolute path** — Docker does not expand `~` |

---

## Quick start

```bash
cp .env.example .env     # fill in MINIMAX_API_KEY, TELEGRAM_BOT_TOKEN, GH_TOKEN
docker compose up -d --build
docker logs -f hermes-telegram
```

Verify:

```bash
docker exec hermes-telegram hermes --version
docker exec hermes-telegram hermes skills list
docker exec hermes-telegram hermes mcp list
docker exec hermes-telegram hermes prompt-size
```

---

## Upgrading Hermes

The version lives in two build args, both overridable from `.env`:

```env
HERMES_VERSION=1.0.0
HERMES_TAG=v1.0.0
```

Bumping `HERMES_TAG` is what invalidates the clone layer. Without a build
argument, `git clone --depth 1` stays cached and the image keeps shipping a
months-old Hermes no matter how often you rebuild.

```bash
# 1. bump the tag
sed -i 's/^HERMES_TAG=.*/HERMES_TAG=v1.1.0/' .env
# 2. rebuild and redeploy
docker compose up -d --build
# 3. let Hermes migrate its own config
docker exec hermes-telegram hermes config migrate
docker exec hermes-telegram hermes doctor --fix
```

> Hermes stores its release channel and migration state in `$HERMES_HOME`.
> Run `hermes config migrate` after the first boot with a new version, then
> `hermes doctor` to confirm nothing is left to fix.

---

## Tools

### MCP servers

| Server | Purpose | Needs |
|---|---|---|
| `minimax` | web search + image understanding | `MINIMAX_API_KEY` |
| `github` | repos, issues, PRs | live `GH_TOKEN` |
| `filesystem` | local file ops, scoped to `/tmp` + `/root` | — |
| `ssh` | audited, policy-gated remote shell | mounted key + `SSH_HOST`/`SSH_USER` |

The `ssh` server's arguments are rendered from the environment at startup.
Hermes v0.17 did **not** expand `${VAR}` inside MCP args — it launched
`ssh-mcp --host=${SSH_HOST}`, literally. The template rendering in
`entrypoint.sh` makes that impossible to get wrong again.

### Skills

Skills are the capability pack; each is a directory with a `SKILL.md`.

- **upstream** — 44 skills ship with Hermes (`software-development`,
  `research`, `devops`, `web`, …), synced from the image on every start.
- **superpowers** — 15 skills from `obra/superpowers`, pinned to a commit:
  `brainstorming`, `writing-plans`, `executing-plans`,
  `subagent-driven-development`, `systematic-debugging`,
  `test-driven-development`, `using-git-worktrees`, `requesting-code-review`,
  `receiving-code-review`, `dispatching-parallel-agents`,
  `finishing-a-development-branch`, `diagnosing-superpowers`,
  `using-superpowers`.
- **yours** — anything you drop in `$HERMES_HOME/skills` (e.g. `vps-deploy`)
  survives image rebuilds because it lives in the volume. Keep a copy in the
  repo so it is not lost with the volume.

Load the relevant skill *before* the work. A skill the agent never loads is
dead weight.

### Toolsets

`config.yaml` disables the toolsets whose system dependencies or API keys are
missing. Every enabled toolset ships its full JSON schema to the model on
every request — the disabled ones were ~40 KB of schemas for tools that
could not run.

Re-enable one by removing it from `agent.disabled_toolsets` once its
dependency exists.

---

## Prompt budget

```bash
docker exec hermes-telegram hermes prompt-size
```

On the pre-upgrade image this reported **12.6 KB of system prompt** plus
**41.3 KB of tool schemas across 16 toolsets** — the schemas dominated.
Disabling the dead toolsets and adding `AGENTS.md` moves the balance towards
the context that actually describes your estate.

`AGENTS.md` is written with `## Session Startup` and `## Red Lines` sections
because Hermes v1.0.0 re-injects those two sections after a context
compaction (`agents.defaults.compaction.postCompactionSections`).

---

## Deploy flow (Dokploy)

Dokploy redeploys by **cloning the repo fresh** into
`/etc/dokploy/compose/<name>/code` and running
`docker compose -p <name> -f <file>.yml up -d --build`.

**Manual edits to that directory are wiped on the next deploy.** The git
repository is the only source of truth.

---

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| MCP `ssh` starts but cannot connect | args not rendered, or key not mounted | check `ps aux \| grep ssh-mcp` for literal `${...}`; check `SSH_KEY_SOURCE` is absolute and the file exists |
| MCP `github` returns 401 | expired token | rotate `GH_TOKEN` |
| `hermes --version` shows an old release | the volume is shadowing the image | the entrypoint relinks `$HERMES_HOME/hermes-agent`; check the log line "replacing stale ..." |
| New skills do not appear | the volume owns `$HERMES_HOME/skills` | the entrypoint syncs on every start; check for "skills sync" in the logs |
| Telegram polling timeouts | `api.telegram.org` unreachable | Hermes falls back to a pinned IP; check egress |
| `/root/.ssh/id_rsa` is a directory | Docker created it because the host path did not exist | set an absolute `SSH_KEY_SOURCE` pointing at a real file |
