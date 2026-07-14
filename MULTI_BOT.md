# Multi-Bot Operator Guide

A practical setup-and-operations doc for the multi-Telegram-bot orchestration
layered on top of upstream `openab`. Hand this whole file to an LLM coder
plus the repo and they can reproduce, extend, or operate the setup without
needing the chat history that built it.

## TL;DR

Each Telegram bot runs as an independent **triplet**:

```
Telegram ─HTTPS POST─▶ trycloudflare.com (per-bot URL)
                         │
                         ▼
                    cloudflared (per-bot)
                         │
                         ▼  http://localhost:<port>
              openab-gw-<slug> (Docker, per-bot, loopback bind)
                         │
                         ▼  ws://localhost:<port>/ws
                    openab (per-bot Rust process)
                         │
                         ▼  ACP stdio JSON-RPC
                  <agent-cli> (per-session subprocess)
```

Local source of truth: `bots.toml` (gitignored because it can contain deployment
identifiers). Sanitized template: [`bots.toml.example`](./bots.toml.example).
Orchestrator: [`bots.sh`](./bots.sh). Per-bot runtime state: `bots/<slug>/`.

## For LLM agents — common requests → commands

| User says | Run |
|---|---|
| "Show me what's running" | `./bots.sh status` |
| "Tail the logs for bot X" | `./bots.sh logs <slug>` (default `openab`; also `gateway`, `tunnel`) |
| "Add a new bot for repo Y with agent Z" | `./bots.sh add` — interactive, walks @BotFather steps. Then `./bots.sh up <slug>` |
| "Bot X stopped responding" | First `./bots.sh status`. If `WEBHOOK_OK=MISMATCH`, run `./bots.sh rotate-webhook <slug>` |
| "Change bot X to use a different agent" | `./bots.sh switch <slug> <new-agent>` |
| "Stop everything" | `./bots.sh down` |
| "Start everything after a reboot" | `./bots.sh up` (rebuilds all from `bots.toml`) |
| "Remove bot X completely" | `./bots.sh down <slug>` → delete its `[[bot]]` block from `bots.toml` → `rm -rf bots/<slug>` → delete the bot in @BotFather |

If a Telegram setWebhook call returns "Failed to resolve host" right after
starting a tunnel, that's **expected** — Telegram's DNS resolvers take 3-10
minutes to see freshly-issued `trycloudflare.com` hostnames. The orchestrator
retries silently for up to 12 minutes. Do not panic; do not switch tunnel
providers on the first failure.

## What's on disk

```
openab/
├── bots.toml                  # LOCAL source of truth — gitignored
├── bots.toml.example          # sanitized, tracked starting template
├── bots.sh                    # orchestrator (subcommands: up, down, status, logs, add, rotate-webhook, switch)
├── target/release/openab      # one binary, multiple processes
├── legacy/                    # archived single-bot artifacts (rollback only)
└── bots/
    ├── _helper.py             # TOML parsing + render helper (Python 3.11+ tomllib)
    └── <slug>/
        ├── config.toml        # GENERATED from bots.toml — do not edit
        ├── env                # mode 600 — TELEGRAM_BOT_TOKEN, TELEGRAM_SECRET_TOKEN, GATEWAY_WS_TOKEN, TELEGRAM_BOT_USERNAME
        ├── gateway.cid        # docker container id
        ├── openab.pid         # openab process pid
        ├── tunnel.pid         # cloudflared pid
        ├── tunnel.url         # current trycloudflare URL (rotates per restart)
        ├── webhook.url        # the URL last registered with Telegram
        ├── last-error         # human-readable last failure (only when `up` failed)
        └── logs/
            ├── gateway.log    # `docker logs` mirror
            ├── openab.log     # openab stdout/stderr
            └── tunnel.log     # cloudflared stdout/stderr (we grep this for the URL)
```

`bots.toml` and per-bot runtime state are gitignored. Keep only sanitized
examples in `bots.toml.example` (see [.gitignore](./.gitignore)).

## bots.toml schema

```toml
[defaults]
gateway_image      = "ghcr.io/openabdev/openab-gateway:0.1.0"
openab_binary      = "target/release/openab"
cloudflared_binary = "cloudflared"
port_range         = [8080, 8099]
gateway_platform   = "telegram"

[[bot]]
slug          = "hermes"                  # [a-z0-9-]+, unique, used in filenames
agent         = "copilot"                 # claude | codex | copilot | kiro | gemini | opencode
working_dir   = "/path/to/repository"     # agent's cwd — controls file access scope
bot_username  = "example_bot"             # for @mention gating in groups
allowed_users = ["123456789"]             # Telegram user ids; empty list = open to all (not recommended)
port          = 8080                      # optional; auto-allocated from port_range if omitted
env_file      = "bots/hermes/env"         # mode 600; holds the secrets
agent_args        = ["--acp", "--stdio"]  # optional — agent-specific defaults applied if omitted
agent_inherit_env = ["HOME", "PATH", "USER"]  # optional — env vars to pass through to agent
```

Agent defaults applied automatically when `agent_args` is omitted:

| `agent` | command | default args |
|---|---|---|
| `claude` | `claude-agent-acp` | `[]` |
| `codex` | `codex-acp` | `[]` |
| `copilot` | `copilot` | `["--acp", "--stdio"]` |
| `kiro` | `kiro-cli` | `["acp", "--trust-all-tools"]` |
| `gemini` | `gemini` | `["--acp"]` |
| `opencode` | `opencode` | `["acp"]` |

## Adding a new bot — full recipe

### 1. Create the Telegram bot

Open `@BotFather` in Telegram:

1. `/newbot` → pick a human name and a username ending in `bot`.
2. Copy the HTTP API token (looks like `12345:AAH...`).
3. `/setprivacy` → select your bot → **Disable** (lets the bot see all group messages; irrelevant for DM-only use).
4. Save the bot's **username** (without `@`) for the next step.

### 2. Get your Telegram user ID

DM `@userinfobot` or `@RawDataBot`; it replies with your numeric ID. Used to
populate `allowed_users` so only you can talk to the bot.

### 3. Run `./bots.sh add`

Interactive prompts for: slug, agent, working_dir (absolute path), bot
username, your Telegram user ID, bot token. Generates a per-bot `env` file
(mode 600) with random `TELEGRAM_SECRET_TOKEN` and `GATEWAY_WS_TOKEN`, then
appends a `[[bot]]` block to `bots.toml`.

### 4. Start it

```bash
./bots.sh up <slug>
```

First `up` after `add` will wait ~3-10 minutes during `registering webhook`
while Telegram's DNS catches up. Subsequent `up` for the same slug has the
same wait because trycloudflare hands out a new hostname every time.

### 5. Test

DM the bot. Look for the emoji reaction sequence: 👀 → 🤔 → reply.

## Fresh-machine setup

If reproducing this on a different Mac (or after wiping `~/Developer/...`):

```bash
# Repo
cd /path/to/openab

# 1. Tools
brew install cloudflared            # public-HTTPS tunnel
brew install docker                 # if not already (or Docker Desktop)

# 2. Rust toolchain (only if cargo is missing)
curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh

# 3. ACP adapters (choose which agents you want)
npm i -g @agentclientprotocol/claude-agent-acp \
        @zed-industries/codex-acp

# 4. Agent CLIs (auth each one separately — see table below)
#    Claude Code, Codex, Copilot CLI, kiro-cli, gemini, opencode

# 5. Build openab
cargo build --release

# 6. Python 3.11+ required for bots/_helper.py (tomllib)
python3 --version                   # macOS Sequoia ships 3.13; older may need: brew install python@3.12

# 7. Create the local source of truth, then add bots
cp bots.toml.example bots.toml
./bots.sh add
./bots.sh up <slug>
```

### Agent authentication (one-time per agent CLI)

Agent state lives in `~/`; shared across all bots that use the same agent.

| Agent | Auth command | Auth lives in |
|---|---|---|
| `claude` | Already logged in via Claude Code session, or `claude auth login` | `~/.claude/` |
| `codex` | `codex login --device-auth` | `~/.codex/auth.json` |
| `copilot` | `gh auth login -p https -w` + any prior `copilot` interactive use | `~/.copilot/`, `~/.config/gh/` |
| `kiro` | `kiro-cli login --use-device-flow` | `~/.kiro/` + system keychain |
| `gemini` | `gemini` interactive once | `~/.config/google/gemini/` |
| `opencode` | `opencode auth login` | `~/.local/share/opencode/` |

## Day-to-day operations

### Status

```bash
./bots.sh status
```

Shows per-slug: agent, working_dir, port, gateway container state
(`running`/`exited`/`missing`), openab pid, tunnel URL, and **`WEBHOOK_OK`**
which compares the local `webhook.url` against `getWebhookInfo` from the
Telegram API. `MISMATCH` means the live webhook on Telegram's side doesn't
point at the running tunnel — usually because the tunnel was restarted but
setWebhook wasn't re-run; fix with `./bots.sh rotate-webhook <slug>`.

### Logs

```bash
./bots.sh logs <slug>          # default: openab.log
./bots.sh logs <slug> gateway  # docker logs -f openab-gw-<slug>
./bots.sh logs <slug> tunnel   # cloudflared
```

### Restart one bot

```bash
./bots.sh down <slug> && ./bots.sh up <slug>
```

### Restart only the tunnel (fast recovery)

```bash
./bots.sh rotate-webhook <slug>
```

Kills the tunnel, starts a fresh one, re-registers the webhook. openab and
the gateway keep running — session pool is preserved.

### Switch agent for a bot

```bash
./bots.sh switch <slug> <new-agent>
```

Switching resets `agent_args` and `agent_inherit_env` to the selected agent's
defaults before restarting, so options from the previous agent cannot leak
across the change.

Mutates `bots.toml`, regenerates `bots/<slug>/config.toml`, restarts that bot.

## Troubleshooting

### "Failed to resolve host" from setWebhook

Expected on a freshly-issued trycloudflare hostname. The orchestrator retries
silently for 12 minutes. If it actually exceeds 12 min, the hostname likely
won't resolve at all — kill the tunnel and `up` the bot again to roll a new
hostname:

```bash
./bots.sh rotate-webhook <slug>
```

If the same problem persists across multiple new hostnames, the underlying
issue is upstream (Telegram DNS regional outage, cloudflared service
degradation). Real fix: switch to **named Cloudflare Tunnels** (stable URLs,
no propagation wait). Requires a domain on Cloudflare DNS. Not currently
supported by `bots.sh` — would extend `[[bot]]` schema with
`tunnel_hostname = "subdomain.yourdomain.com"` and use `cloudflared tunnel
run` instead of `cloudflared tunnel --url`.

### Bot stopped responding mid-day

`./bots.sh status` first.

- `WEBHOOK_OK = MISMATCH` → cloudflared tunnel restarted at some point. Run
  `./bots.sh rotate-webhook <slug>`.
- `GATEWAY = exited` or `missing` → `docker logs openab-gw-<slug>` to see why.
  Usually a crash; `./bots.sh up <slug>` to rebuild.
- `OPENAB = dead` → `./bots.sh logs <slug>` — likely the agent CLI crashed or
  auth expired. Re-auth (see table above) then `./bots.sh up <slug>`.

### Port collision

`./bots.sh up <slug>` reports a port collision when starting the gateway.
Check `lsof -nP -iTCP:<port> -sTCP:LISTEN` for what's holding it. Either kill
that process or set a different `port` in `bots.toml` for the bot.

### "command not found: claude-agent-acp" (or any other agent)

The agent CLI isn't on PATH for the shell that openab was launched from. If
launching from a non-login shell (e.g. nohup'd from a CI runner), the
agent's install path (e.g. `~/.nvm/.../bin`) may not be in PATH. Fix by
prepending it in your `bots/<slug>/env`:

```
PATH=/path/to/node/bin:/usr/local/bin:/usr/bin:/bin
```

(Then add `"PATH"` to `agent_inherit_env` in `bots.toml`.)

### Working_dir security

The agent process runs with full permissions of your user. `working_dir`
controls the cwd but does not sandbox file access — Claude/Codex/Copilot/Kiro
can `cd` and read/write anywhere your user can. Mitigation: keep
`allowed_users` tight (only your own Telegram ID), and prefer specific repo
paths over a broad home-directory path for `working_dir`.

For Copilot specifically: `--add-dir` flag restricts file ops to listed
paths. Add to `agent_args`:

```toml
agent_args = ["--acp", "--stdio", "--add-dir", "/path/to/repo"]
```

### Tunnel rotation makes URLs unstable

Every `up` and every `rotate-webhook` issues a new trycloudflare hostname.
If you restart bots often, you'll pay the 3-10 min DNS wait every time. The
permanent fix is named Cloudflare Tunnels (see "Failed to resolve host"
section above).

## How it interacts with upstream openab

- The orchestrator is **strictly additive** — `target/release/openab` is the
  unmodified upstream binary. `config.toml.example`, `src/`, `gateway/` are
  unchanged.
- The generated `bots/<slug>/config.toml` matches the shape openab expects;
  `${GATEWAY_WS_TOKEN}` interpolation happens inside openab via
  `src/config.rs` `expand_env_vars()`.
- One openab can only connect to one gateway (`src/config.rs:72` — `gateway:
  Option<GatewayConfig>`), one gateway can only handle one Telegram bot token
  (`gateway/src/main.rs:38`). That's why multi-bot = N independent triplets.
- Upgrading openab: pull upstream, `cargo build --release`, `./bots.sh down &&
  ./bots.sh up`. No changes to `bots.toml`.

## Things I would add later

- Named Cloudflare Tunnels (stable URLs, no DNS-wait pain) — schema change
  + branching launch logic in `bots.sh`.
- `launchd` plist generator for autostart on Mac boot.
- Slack/Discord adapters in `bots.toml` (currently Telegram-only).
- Health-check loop that watches `WEBHOOK_OK=MISMATCH` and auto-runs
  `rotate-webhook`.
- `./bots.sh remove <slug>` to handle the full delete (env, runtime state,
  `[[bot]]` block) — currently manual.
