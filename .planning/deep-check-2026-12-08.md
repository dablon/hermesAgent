# Deep check — Hermes Agent stack (hermesAgent) · 2026-12-08

**Subject:** `github.com/dablon/hermesAgent` → deployed on OVH1 (`158.69.220.156`)
as the Dokploy compose `hermes-agent-pzilyv` → container `hermes-telegram`.

**Baseline measured:** Hermes Agent **v0.17.0 (2026-06-19)**, upstream commit
`c6575df` (2026-06-25). Image rebuilt 2026-09-15 — and still running the June
commit.

**Target:** Hermes Agent **v1.0.0 "The Olympus Release"** (published 2026-12-08).

---

## 1. Executive summary

| # | Finding | Severity | Status |
|---|---|---|---|
| F1 | The image can never upgrade Hermes: the checkout + venv live inside the state volume | **Critical** | fixed |
| F2 | The Dockerfile's `git clone --depth 1` is a cached layer → months-old Hermes forever | **Critical** | fixed |
| F3 | "Powers" (superpowers) were never installed: `nico-hermes/superpowers` is 404 and the failure was swallowed | **Critical** | fixed |
| F4 | The SSH MCP server was started with the literal string `${SSH_HOST}` | **Critical** | fixed |
| F5 | The SSH key was never mounted — Docker created a *directory* where the file should be | **Critical** | fixed |
| F6 | `GATEWAY_ALLOW_ALL_USERS=true` — anyone with the bot token could drive the agent | **Critical** | fixed |
| F7 | Python 3.11 vs v1.0.0's `python_version >= '3.14'` gates → a degraded install | **Critical** | fixed |
| F8 | 41 KB of tool schemas for toolsets that cannot run | High | fixed |
| F9 | 0 bytes of project context (`AGENTS.md` absent) | High | fixed |
| F10 | `GH_TOKEN` expired → the github MCP answers 401 on every call | High | needs a token |
| F11 | `cargo` cannot build: rustup without a C compiler | Medium | fixed (dropped rust, added build-essential) |
| F12 | `ARG` before `FROM` → `ANTHROPIC_*` env vars baked as empty strings | Medium | fixed |
| F13 | `vm-cli` was hand-built inside the running container → lost on every rebuild | Medium | fixed |
| F14 | Telegram `api.telegram.org` unreachable → polling timeouts | Medium | v1.0.0 improves recovery |
| F15 | Repo divergence: local `main` is 1 ahead / 1 behind `origin/main` | Low | noted |
| F16 | v1.0.0's own `Pillow==13.0.0` vs `browser-harness` `pillow==12.3.0` → release does not resolve | **Critical** | worked around (override file) |
| F17 | NodeSource has no Debian 13 repo → the build silently got Node 20 without npm | High | fixed (official tarball, sha256-pinned) |
| F18 | `chrome`/`computer_use` need a browser the image never installed | High | fixed (Debian chromium + baked path file) |
| F19 | `vision` toolset still reports "system dependency not met" | Low | pre-existing, see §9 |
| F20 | Merge commit `3e3be27` silently dropped the service `volumes:` block → no state volume, no config template, no SSH key on the live container | **Critical** | fixed on the host, **repo still needs it** |
| F21 | The same merge reinstated `GATEWAY_ALLOW_ALL_USERS:-true` with an empty allowlist | **Critical** | fixed, plus an entrypoint guard |
| F22 | npm `github-mcp-server` is not GitHub's server; its MCP handshake answers "Unknown tool: github-mcp-server-mcp" | High | fixed (official Go binary) |
| F23 | `mcp-server-git --repository /root/.hermes` exits: that path is not a git repo | Medium | fixed (per-call repo arg) |
| F24 | Toolsets are selected by the `--toolsets` flag; `GITHUB_TOOLSETS` in `env:` is never read | Medium | fixed |
| F25 | Deleting `$HERMES_HOME/.env` puts Telegram into `fatal / missing_credentials` on reconnect | High | fixed (entrypoint materialises it) |

---

## 2. The "powers" question

`Dockerfile` referenced `nico-hermes/superpowers`:

```dockerfile
&& curl -fsSL https://raw.githubusercontent.com/nico-hermes/superpowers/main/skills/gsd \
       -o /root/.claude/skills/gsd \
```

That repository returns **HTTP 404**. The shell then parsed the layer as
`(((mkdir && cp) || true) && curl1) && curl2) || true`, so the **final `|| true`
swallowed the failure**: the build reported success, the skill was never
written, and `/root/.claude/skills` ended up empty (0 entries).

The upstream project is alive: **`obra/superpowers`** → 15 skills, each a
directory with a `SKILL.md` — exactly the shape Hermes' skill loader expects.
It is now pinned to commit `22f0b46` (tag `v7.0.2`) and installed into
`/opt/hermes-skills`, then synced into `$HERMES_HOME/skills` on every start.

---

## 3. Tools

### 3.1 MCP servers — measured, not assumed

| Server | Process argv on the live container | Verdict |
|---|---|---|
| `minimax` | `uv tool uvx minimax-coding-plan-mcp -y` | working |
| `filesystem` | `mcp-server-filesystem /tmp /root` | working |
| `github` | `mcp-server-github` | running, **every call 401** (expired token) |
| `ssh` | `ssh-mcp --host=${SSH_HOST} --user=${SSH_USER} --key=${SSH_KEY_PATH}` | **literal `${...}` — dead** |

`ps aux` is the proof: the placeholders were never substituted. Hermes v0.17
has no env expansion for MCP server args; v1.0.0 added `_expand_env_vars` to
`hermes_cli/config.py`, but relying on the version to fix it is fragile.

**Fix:** `config.yaml` is now a *template*. `entrypoint.sh` renders it with
`envsubst` into `$HERMES_HOME/config.yaml` before Hermes starts. Version-proof.

### 3.1b MCP packages — three were wrong or missing

| Config said | Reality | Now |
|---|---|---|
| `@modelcontextprotocol/server-github@2025.4.8` | npm marks it **ARCHIVED** — *"no security guarantees"* | `github-mcp-server@1.8.7` — the official, maintained server (`github-mcp-server-mcp` stdio entry point) |
| `@modelcontextprotocol/server-filesystem` (unpinned) | fine, but unpinned | pinned `@2.4.2` (not deprecated) |
| `ssh-mcp` (unpinned) | fine, but unpinned | pinned `@2.31.1` |
| fetch: **disabled** — *"package doesn't exist in npm registry"* | correct: it is not on npm. It **is** on PyPI, maintained | `uvx mcp-server-fetch` (PyPI 2026.12.5) — **gap closed** |
| git: absent | no npm package exists | `uvx mcp-server-git` (PyPI 2026.12.5) |

The old config also disabled `resources`/`prompts` on the GitHub server to
work around `Method not found`. The official server declares those
capabilities properly, so the workaround is gone.

### 3.2 The SSH key never existed

The compose mounted `${SSH_KEY_PATH:-~/.ssh/id_rsa}:/root/.ssh/id_rsa`.
Docker does **not** expand `~` in a volume source, and
`/home/nalcaraz/.ssh/id_rsa` did not exist on OVH1 — so Docker created a
**directory** at that path. Inside the container:

```
drw------- 2 root root 4096 Jul 30 21:59 id_rsa     <-- a directory
```

`ssh` therefore failed with `Load key "/root/.ssh/id_rsa": Is a directory`.
OVH1's `nalcaraz` had **no private key at all** (only `authorized_keys`), and
the container's `id_ed25519` was rejected by OVH2.

**Fixed:** the existing `id_rsa` was provisioned to OVH1
(`/home/nalcaraz/.ssh/id_rsa`, 0600) and OVH1→OVH2 now authenticates.

### 3.3 Toolsets — capability was amputated, not fixed

`hermes prompt-size` on the old image:

```
System prompt total :   12,622 B
Tool schemas        :   41,334 B  (40.4 KB, 16 tools)
```

`hermes doctor` reported these as unusable:

| Toolset | Why it was dead | What was done |
|---|---|---|
| `browser`, `computer_use` | system dependency not met | **Chromium is now installed in the image** (+ the X/GTK libraries, which the old image already had but without a browser) and `xvfb` gives computer_use a display |
| `vision` | "system dependency not met" | the primary model (MiniMax M2.7) accepts images over the Anthropic-compatible endpoint |
| `web` | missing EXA / TAVILY / FIRECRAWL / PARALLEL keys | the v1.0.0 `ddgs` extra gives a DuckDuckGo backend with **no API key**; the minimax MCP also provides `web_search` |
| `image_gen`, `video`, `video_gen` | need a provider key | still disabled, but each one is now a **single documented key** away (see `.env.example`) rather than a silent hole |
| `x_search` | needs `XAI_API_KEY` | same |
| `homeassistant`, `spotify` | need credentials | same |
| `context_engine` | retired upstream | retired |
| `yuanbao` | a CN platform, not part of this estate | disabled |

So the toolsets that could be made to work **are** enabled; only the ones that
genuinely need a paid credential stay off, and each of those is one env var
from being enabled.

v1.0.0 also lazy-loads `tts` and `manage_connections` through Tool Search and
trims ~2,600 tokens of tool schema per request on its own — so the prompt
budget no longer has to be paid for with missing capabilities.

### 3.4 Skills — 8 registered, and the pack that was missing

`hermes skills list` on the old image:

```
vps-deploy | github-auth | github-repo-management | ocr-and-documents
city-route-planning | curl-web-research | hermes-agent-skill-aut… | plan
0 hub-installed, 5 builtin, 3 local
```

Note the 16 *directories* under `$HERMES_HOME/skills` are **categories**, not
skills — only directories containing a `SKILL.md`/`DESCRIPTION.md` register.
So the real count was 8, and zero of them came from superpowers.

After the upgrade the pack adds `brainstorming`, `writing-plans`,
`executing-plans`, `subagent-driven-development`, `systematic-debugging`,
`test-driven-development`, `using-git-worktrees`, `requesting-code-review`,
`receiving-code-review`, `dispatching-parallel-agents`,
`finishing-a-development-branch`, `diagnosing-superpowers`,
`using-superpowers`.

`vps-deploy`, `city-route-planning` and `curl-web-research` are **yours** and
live in the volume, so they survive rebuilds — but they are *not in the repo*.
Keep a copy under version control.

### 3.5 Toolchain gaps

| Tool | State on the old image | Note |
|---|---|---|
| Python | 3.11.16 | v1.0.0 gates core deps on `>= 3.14` → **degraded install** |
| Node | 22.23.2 | |
| Go | 1.22.2 | `vm-cli` needs Go to build |
| cargo | 1.98.1 | **`cc` not found** — rustup without a C compiler, could never build |
| `vm-cli` | present at `/root/bin/vm-cli` | hand-built in the running container → **lost on rebuild** |
| `ssHPASS` | **missing** | the `vps-deploy` skill depends on it |

---

## 4. System prompts

### 4.1 The context was empty

```
Prompt tiers:
  stable (identity/guidance/skills)   :    9,704 B
  context (AGENTS.md/cwd files)       :        0 B     <-- nothing
  volatile (memory/profile/timestamp) :    2,916 B
```

Hermes auto-injects `AGENTS.md`, `SOUL.md`, `CLAUDE.md`, `.cursorrules`,
`.hermes.md`, `MEMORY.md` and `USER.md`. The stack had only `SOUL.md` — 948
bytes of generic persona. **Zero** estate, workflow, tooling or safety
context.

`AGENTS.md` now carries it, structured with the two headings Hermes v1.0.0
re-injects after a compaction
(`agents.defaults.compaction.postCompactionSections` →
`["Session Startup", "Red Lines"]`):

- `## Session Startup` — the estate map (OVH1/OVH2, Dokploy's
  clone-fresh-and-rebuild deploy flow, `vm-cli` and its quirks)
- `## Red Lines` — no unattended merges to main, no secrets in argv, no
  `chmod 777` on secrets, confirm before touching a running service, no
  blanket `docker system prune -a`, no muting a red check instead of fixing it
- plus the tooling map and the skill index

### 4.2 `SOUL.md`

Kept as the identity layer (voice, defaults, what to avoid), with the
process-narration rule made explicit ("finished work gets a short report:
what changed, what is verified, what is left").

### 4.3 Prompt budget

| | Before | After (target) |
|---|---|---|
| System prompt | 12.6 KB | ~9 KB + `AGENTS.md` context |
| Tool schemas | 41.3 KB (16 toolsets) | ~2 KB (dead toolsets off) |
| Project context | **0 B** | `AGENTS.md` |

Re-measure with `hermes prompt-size` after deploy.

---

## 5. Upgrade blockers

### 5.1 Python — 3.14 is mandatory

`pyproject.toml` (v1.0.0) gates **all 48 core dependencies** on
`python_version >= '3.14'`. Not a downgrade on 3.13 — they are *absent*, and
the agent cannot run. The old image shipped 3.11.

Base image is now `python:3.14-slim`.

### 5.1b An upstream dependency conflict in v1.0.0 itself

`hermes-agent` pins `Pillow==13.0.0`; its own `browser-harness==0.1.13` pins
`pillow==12.3.0`. No version satisfies both, so the install fails outright:

```
Because browser-harness==0.1.13 depends on pillow==12.3.0 and
hermes-agent==0.0.0 depends on pillow==13.0.0, we can conclude that
hermes-agent==0.0.0 and pillow==13.0.0 are incompatible.
```

Worked around with an **override file** (uv's `--override` takes a *file
path*, not an inline requirement — that cost one failed build):

```
printf 'Pillow==12.3.0\n' > /tmp/hermes-override.txt
uv pip install --override /tmp/hermes-override.txt -e ".[mcp,telegram,...]"
```

Pillow 12.3.0 ships cp314 manylinux x86_64 wheels, so it installs cleanly.
Remove the override when upstream fixes the pin.

### 5.2 Node

NodeSource has **no repo for Debian 13 (trixie)**, and its `setup_24.x`
script exits 0 while printing "unsupported" — so the build silently fell
through to Debian's `nodejs` 20, which does not even ship npm. Node is now
installed from the official tarball, pinned by sha256 (`v24.23.0`).

### 5.3 The stale-checkout trap

`hermes_cli/banner.py` (v1.0.0) says it outright:

> Prefers the running code's location: `$HERMES_HOME/hermes-agent/` may be a
> stale copy carried over by `--clone-all`.

`hermes_cli/backup.py` also excludes `hermes-agent` from backups — *"the
codebase repo — re-clone instead"*.

With the checkout inside the state volume, the image's version can never win.
**Fixed:** the checkout and venv live at `/opt/hermes/hermes-agent` in the
image; the entrypoint replaces any stale volume copy with a symlink.

### 5.3 The cached clone layer

`git clone --depth 1` with no `ARG` → the layer is cached → the image shipped
the 2026-06-25 commit even though it was rebuilt on 2026-09-15. Now
`ARG HERMES_TAG` busts the layer.

### 5.6 Chromium — the resolution order matters

`hermes_cli/browser_runtime.py` resolves the browser in this order:

1. `browser.executable_path` from the config
2. pm's own installed chromium
3. **`/etc/hermes/chromium-executable-path`** — the file the official image
   writes
4. a system `chromium` on PATH — but **only on targets pm does not build for**

So a Debian `chromium` alone is not enough here: step 4 is skipped because pm
*does* publish chromium on linux-x64. The image now writes the baked path
file **and** pins `browser.executable_path` in the config.

`pm.ensure("chromium")` was tried first and silently installed nothing —
pm needs its own runtime bootstrap. The Playwright CDN route also fails on
this network: `cdn.playwright.dev` is behind a TLS-intercepting proxy
(`CERTIFICATE_VERIFY_FAILED: self-signed certificate in certificate chain`),
the same thing that makes DNS flaky.

### 5.7 v1.0.0's first-run bootstrap — plan for it

On first boot v1.0.0 does a lot before it serves anything:

```
completing source-update dependencies...
  → Installing Python dependencies…  → Preparing Node dependencies…
  → Building the TUI…                 → Building the web UI…
✓ Code updated!   ✓ Fetched release history
→ Syncing bundled skills... + 9 new
→ Installed default plugin 'google' / 'hermes-mobile-app-connector' / 'qqbot' / 'weixin'
→ Installing chromium (default tool)…  ⚠ failed (playwright CDN, TLS proxy)
→ Installing cua-driver (default tool)…
```

This writes into the state volume, so it is a **one-time** cost. The deploy
therefore waits for the container to report `Up` before verifying.

It also **rewrites the config** (migrations, plugin list). That is why the
first `hermes mcp list` after a fresh volume reported "No MCP servers
configured": the bootstrap had not finished yet. After it completes, all six
MCP servers are present and enabled.

### 5.8 The context tier was zero

`hermes prompt-size` on the old image:

```
context (AGENTS.md/cwd files)       :        0 B
```

Hermes loads `AGENTS.md` / `SOUL.md` from the **working directory**. The
container's default CWD is `/`, so the estate context was never in the
prompt. The entrypoint now `cd`s to `$HERMES_HOME`, and
`agents.defaults.cwd` is pinned to match:

```
context (AGENTS.md/cwd files)       :    6,396 B  (6.2 KB)
```

### 5.9 The `ARG`-before-`FROM` bug

```dockerfile
ARG base_url=https://api.minimax.io/anthropic   # before FROM
FROM python:3.11-slim
ENV ANTHROPIC_BASE_URL=${base_url}             # -> empty
```

An `ARG` declared before `FROM` is only usable on the `FROM` line. The live
container confirmed it:

```
ANTHROPIC_BASE_URL=
ANTHROPIC_AUTH_TOKEN=
ANTHROPIC_MODEL=
```

All empty. Re-declared after `FROM` in the new Dockerfile.

### 5.5 What v1.0.0 changes that affects this stack

- **Telegram reliability sweep** — polling recovery, flood-ban handling,
  media upload retries, forum topics. Directly relevant: the live container
  was failing with `telegram.error.TimedOut` and falling back to a pinned IP.
- **Unattended turns cannot ship code** — cron/routine/webhook turns now
  refuse merges, releases and pushes to `main`. This is a behaviour change for
  any scheduled work.
- **`/reload mcp` / `/reload skills`** — the slash commands were consolidated.
- **Messaging platforms moved to plugins** — Telegram stayed in core; Feishu,
  Weixin, QQ, DingTalk, WeCom, Yuanbao are now plugins.
- **Memory providers** — ByteRover/RetainDB moved out of core; the built-in
  provider is unaffected.
- **Fallback pools** — a fallback is now announced the moment it happens, and
  a dead primary hands over immediately.

---

## 6. Credentials — the ones that need you

| Credential | State | Action |
|---|---|---|
| `MINIMAX_API_KEY` | **valid** (HTTP 200) | none |
| `TELEGRAM_BOT_TOKEN` | valid (bot connected) | none |
| `GH_TOKEN` / `GITHUB_TOKEN` | **401 — expired** | rotate; every github MCP call fails |
| `SSH` key on OVH1 | **did not exist** | provisioned from the existing `id_rsa`; OVH1→OVH2 now works |
| `OLLAMA_API_KEY` | referenced, unset | removed from the provider list |

---

## 7. Repo state

```
main        5d0bb16  2026-05-11  fix: update installation script URL and clear venv during setup in Dockerfile
origin/main 8e3981b  2026-07-03  Update docker-compose.yml
```

**Diverged: 1 ahead, 1 behind.** `5d0bb16` (the `install.sh` URL fix and
`uv venv --clear`) was never pushed. The deployed copy is `8e3981b`, i.e. the
commit *without* those fixes.

Decide which line wins before the next deploy:

- keep `8e3981b` and drop `5d0bb16` — but then re-apply `uv venv --clear`
  (it is in the new Dockerfile) and the `install.sh` URL change
- keep `5d0bb16` — but it is not on the deployed line, so it has to be
  rebased

---

## 8. Not changed, on purpose

- **Rust removed** from the image. Nothing in the workflow used cargo, and it
  was broken anyway (no C compiler). `build-essential` is present for
  node-gyp. Saves ~1.5 GB and several minutes per build.
- **The Docker socket is not mounted.** It would give the agent root on the
  host. Remote work goes over SSH, which needs no socket.
- **No commits and no pushes**, per instruction. Everything is in the working
  tree.

---

## 10. The 2026-12-08 deploy, and the trap that is still armed

The upgrade went to OVH1 and verifies **21/21** with `scripts/verify-ovh1.sh`.
But it did not go the planned way, and the reason matters more than the result.

### 10.1 Dokploy deployed a broken merge mid-session

While the image was still being tested locally, the repo was committed and
pushed (`3e3be27` "Refactor Hermes Agent deployment and configuration", merged as
`4a30fd5`), and Dokploy deployed it. The deploy was **green and hollow**:

```
docker inspect hermes-telegram --format '{{json .Mounts}}'   ->  []
hermes mcp list                                              ->  No MCP servers configured.
printenv GATEWAY_ALLOW_ALL_USERS                             ->  true
TELEGRAM_ALLOWED_USERS                                       ->  (empty)
```

The merge result of `docker-compose.yml` had kept the top-level `volumes:`
declaration but **lost the service-level `volumes:` list** — so the state volume,
the config template and the SSH key were all unmounted. The container passed its
healthcheck because the healthcheck only greps for a process name.

Two lessons, both now encoded in `scripts/verify-ovh1.sh`:

1. `Up (healthy)` proves nothing about configuration. Verify the mounts, the MCP
   server count, and the access-control env explicitly.
2. A merge can delete a block without any conflict marker. Diff the *deployed*
   file, not the intended one.

**This is still armed.** The repo's `docker-compose.yml` carries the fix only in
the working tree. Until it is committed, the next Dokploy deploy re-clones
`4a30fd5`, unmounts the volume again, and re-opens the gateway.

### 10.2 Disk, not bandwidth, was the real constraint

OVH1 went to **96% (3.4 GB free)** during this work, which threatens all 13
containers on the host. Reclaimed deliberately, by name:

| Removed | Size | Why it was safe |
|---|---|---|
| `83e4a2238f04` | 3.98 GB | dangling, 2 months old, zero containers referenced it |
| `56e367234fe5` | 4.35 GB | the pre-upgrade image, unreferenced after the recreate |
| build cache | 4.22 GB + 7.59 GB | cache only; Dokploy regenerates it |
| `/root/.npm/_cacache`, `/root/.cache/uv` inside the container | ~530 MB | package caches |

Not touched: `dokploy/dokploy:<none>`, `postgres:<none>`, `redis:<none>` — all
dangling by tag but **actively used by running containers**, so `docker image
prune` alone would not have removed them and `prune -a` would have been a
outage. No volume was deleted.

The plan to stream a 5.15 GB image from the workstation was abandoned: the host
had already built an image **identical to mine except `entrypoint.sh`**, so the
fix shipped as a ~30 MB delta layer instead. End state: 90%, 7.9 GB free.

Also worth knowing: `HERMES_RUNTIME_DIR=/opt/hermes` means pm's tool store
(node 26, its own Chromium, ffmpeg, ripgrep) lands in the **container layer**, not
the state volume. A `docker restart` keeps it; a `--force-recreate` throws it away
and re-downloads ~1.5 GB, which is why a recreate takes ~4 minutes to reach
`telegram connected` rather than seconds.

### 10.3 My own two bugs, found by testing rather than by reading

- **The marker-based file sync was wrong for `config.yaml`.** "Keep the file if it
  differs from the image" cannot tell a hand edit from *Hermes' own* writes. Hermes
  adds `plugins` and `_default_plugins_installed`, so every boot after the first
  treated its config as user-edited and refused to upgrade it — silently leaving
  the broken `github`/`git` MCP entries live. Replaced with a **per-key merge**:
  template keys win, keys the template does not declare are preserved, and
  `_config_version` never moves backwards.
- **Removing `$HERMES_HOME/.env` broke the bot.** I had argued that keeping
  secrets out of the persistent volume was strictly better. It is not: the Telegram
  adapter resolves its token from that file when it *reconnects*, so the gateway
  came up fine and then went `fatal / missing_credentials`. The entrypoint now
  materialises the file from the mounted `.env` with the access-control keys
  already enforced, so it can never be more permissive than the running gateway.

### 10.4 Verified end state

```
Hermes v1.0.0 @ 2e0157dd93, Python 3.14.10, Node 24.23.0, Chromium 156
55 skills enabled (40 builtin + 15 superpowers)
6 MCP servers enabled; ssh-mcp argv carries 142.44.247.203 (not ${SSH_HOST})
OVH2 reachable over ssh from inside the container
context (AGENTS.md) = 6,396 B   tool schemas = 31,907 B / 18 tools
GATEWAY_ALLOW_ALL_USERS=false   TELEGRAM_ALLOWED_USERS=680379077
telegram: connected
```

Still open, and it needs a human: **`GH_TOKEN` is expired** (401). The `github`
MCP server now starts correctly but authenticates with a dead token, so every
GitHub call will fail until it is rotated.
