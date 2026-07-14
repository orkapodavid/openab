#!/usr/bin/env bash
# openab multi-bot orchestrator. Copy bots.toml.example to local bots.toml.
#
# Usage:
#   ./bots.sh up [slug]              start one bot or all
#   ./bots.sh down [slug]            stop one or all
#   ./bots.sh status                 table view of every bot
#   ./bots.sh logs <slug> [which]    tail openab|gateway|tunnel logs (default openab)
#   ./bots.sh add                    interactive: walk BotFather, append [[bot]] to bots.toml
#   ./bots.sh rotate-webhook <slug>  restart tunnel + re-register webhook (fast trycloudflare recovery)
#   ./bots.sh switch <slug> <agent>  change agent for a slug, regenerate config, restart

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"

BOTS_TOML="$ROOT/bots.toml"
HELPER="$ROOT/bots/_helper.py"

# ---------- preflight ----------
python3 -c 'import tomllib' 2>/dev/null || {
    echo "fatal: python3 with tomllib (3.11+) required" >&2
    exit 1
}
[ -f "$BOTS_TOML" ] || {
    echo "fatal: $BOTS_TOML missing; copy bots.toml.example to bots.toml first" >&2
    exit 1
}
[ -f "$HELPER" ]    || { echo "fatal: $HELPER missing" >&2; exit 1; }

# ---------- helper wrappers ----------
# All of these shell out to the python helper for TOML reads/writes.
slugs_all()        { python3 "$HELPER" list; }
field()            { python3 "$HELPER" field "$1" "$2"; }                # field <slug> <name>
default_field()    { python3 "$HELPER" default "$1"; }                   # default <name>
used_ports()       { python3 "$HELPER" used-ports; }
render_config()    { python3 "$HELPER" render "$1" "$2" > "bots/$1/config.toml"; } # render <slug> <port>
slug_exists()      { python3 "$HELPER" exists "$1"; }                    # exists 0/1
toml_append_bot()  { python3 "$HELPER" append-bot "$@"; }
toml_set_agent()   { python3 "$HELPER" set-agent "$@"; }                 # set-agent <slug> <agent>

# ---------- color/output helpers ----------
if [ -t 1 ]; then
    C_DIM=$'\033[2m'; C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YLW=$'\033[33m'; C_BLU=$'\033[34m'; C_RST=$'\033[0m'
else
    C_DIM=''; C_RED=''; C_GRN=''; C_YLW=''; C_BLU=''; C_RST=''
fi
info() { printf '%s\n' "${C_BLU}→${C_RST} $*"; }
ok()   { printf '%s\n' "${C_GRN}✓${C_RST} $*"; }
warn() { printf '%s\n' "${C_YLW}!${C_RST} $*" >&2; }
err()  { printf '%s\n' "${C_RED}✗${C_RST} $*" >&2; }

# ---------- agent template ----------
agent_command() {
    case "$1" in
        claude)   echo "claude-agent-acp" ;;
        codex)    echo "codex-acp" ;;
        copilot)  echo "copilot" ;;
        kiro)     echo "kiro-cli" ;;
        gemini)   echo "gemini" ;;
        opencode) echo "opencode" ;;
        *) return 1 ;;
    esac
}

# ---------- process verification ----------
# Returns 0 if pidfile contains a live pid whose cmdline contains the marker.
is_alive() {
    local pidfile="$1" marker="$2" pid
    [ -s "$pidfile" ] || return 1
    pid="$(cat "$pidfile" 2>/dev/null)"
    [ -n "$pid" ] || return 1
    ps -p "$pid" -o command= 2>/dev/null | grep -qF -- "$marker"
}

container_state() {
    # echo Status (running|exited|...) or "missing"
    local name="$1"
    docker inspect --format='{{.State.Status}}' "$name" 2>/dev/null || echo missing
}

port_free() {
    # 0 if free; 1 if in use
    local port="$1"
    ! lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1
}

# ---------- port allocation ----------
allocate_port_if_needed() {
    local slug="$1" port
    port="$(field "$slug" port)"
    if [ -n "$port" ] && [ "$port" != "None" ]; then
        echo "$port"; return 0
    fi
    local lo hi
    lo="$(default_field 'port_range[0]')"
    hi="$(default_field 'port_range[1]')"
    local claimed
    claimed=" $(used_ports | tr '\n' ' ')"
    local p
    for p in $(seq "$lo" "$hi"); do
        [[ "$claimed" == *" $p "* ]] && continue
        port_free "$p" || continue
        echo "$p"; return 0
    done
    err "no free port in [$lo-$hi]"; return 1
}

# ---------- telegram api ----------
tg_set_webhook() {
    # Telegram's DNS resolvers can take 3-10 minutes to see a freshly-issued
    # trycloudflare.com hostname (cached negative result + slow propagation).
    # Retries silently for up to 12 minutes, with a heartbeat every 60s.
    local token="$1" secret="$2" url="$3"
    local start=$(date +%s) elapsed resp last_err=""
    while :; do
        resp="$(curl -sS --max-time 15 "https://api.telegram.org/bot$token/setWebhook" \
            --data-urlencode "url=$url/webhook/telegram" \
            --data-urlencode "secret_token=$secret")"
        if [[ "$resp" == *'"ok":true'* ]]; then
            elapsed=$(( $(date +%s) - start ))
            [ "$elapsed" -gt 0 ] && info "webhook registered after ${elapsed}s"
            return 0
        fi
        last_err="$resp"
        elapsed=$(( $(date +%s) - start ))
        # one-time hint on the first failure
        if [ "$elapsed" -lt 10 ] && [[ "$resp" == *"Failed to resolve host"* ]]; then
            info "Telegram's DNS hasn't seen ${url#https://} yet — typically 3-10 min for trycloudflare; will keep retrying"
        fi
        if [ "$elapsed" -ge 720 ]; then
            err "setWebhook gave up after 12m. Last error: $last_err"
            return 1
        fi
        # heartbeat every 60s
        if [ $((elapsed % 60)) -lt 10 ]; then
            printf '  %swaiting for DNS… %dm %02ds elapsed%s\n' "$C_DIM" $((elapsed/60)) $((elapsed%60)) "$C_RST" >&2
        fi
        sleep 10
    done
}
tg_delete_webhook() {
    local token="$1"
    curl -fsS --max-time 10 "https://api.telegram.org/bot$token/deleteWebhook" >/dev/null
}
tg_webhook_info() {
    # echoes the registered url, or empty
    local token="$1"
    curl -fsS --max-time 10 "https://api.telegram.org/bot$token/getWebhookInfo" 2>/dev/null \
        | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("result",{}).get("url",""))' 2>/dev/null
}

# ---------- low-level: start/stop pieces ----------

start_gateway() {
    local slug="$1" port="$2"
    local name="openab-gw-$slug" img cidfile="bots/$slug/gateway.cid"
    img="$(default_field gateway_image)"

    # Idempotent: if already running with matching cidfile, reuse
    local st; st="$(container_state "$name")"
    case "$st" in
        running) ok "gateway already running ($name)"; return 0 ;;
        exited|created|dead) docker rm -f "$name" >/dev/null 2>&1 || true ;;
    esac
    rm -f "$cidfile"

    info "starting gateway $name on :$port"
    docker run -d --rm \
        --name "$name" \
        --cidfile "$cidfile" \
        -p "127.0.0.1:$port:8080" \
        -e TELEGRAM_BOT_TOKEN \
        -e TELEGRAM_SECRET_TOKEN \
        -e GATEWAY_WS_TOKEN \
        "$img" >/dev/null
    # health check
    local i
    for i in $(seq 1 20); do
        if curl -fsS --max-time 2 "http://127.0.0.1:$port/health" 2>/dev/null | grep -q ok; then
            ok "gateway healthy"
            return 0
        fi
        sleep 0.5
    done
    err "gateway health check timed out"
    return 1
}

start_openab() {
    local slug="$1"
    local cfg="bots/$slug/config.toml" pidfile="bots/$slug/openab.pid"
    local marker="--config $cfg"

    if is_alive "$pidfile" "$marker"; then
        ok "openab already running (pid $(cat $pidfile))"
        return 0
    fi
    rm -f "$pidfile"

    local bin; bin="$(default_field openab_binary)"
    [ -x "$bin" ] || { err "openab binary missing: $bin"; return 1; }

    info "starting openab"
    nohup "$bin" run --config "$cfg" \
        > "bots/$slug/logs/openab.log" 2>&1 &
    local pid=$!
    echo "$pid" > "$pidfile"
    sleep 1
    if ! is_alive "$pidfile" "$marker"; then
        err "openab failed to start — tail bots/$slug/logs/openab.log"
        return 1
    fi
    ok "openab pid $pid"
}

start_tunnel() {
    local slug="$1" port="$2"
    local pidfile="bots/$slug/tunnel.pid" logf="bots/$slug/logs/tunnel.log"
    local marker="--url http://localhost:$port"

    if is_alive "$pidfile" "$marker"; then
        ok "tunnel already running (pid $(cat $pidfile))"
        return 0
    fi
    rm -f "$pidfile" "bots/$slug/tunnel.url"
    : > "$logf"  # truncate so the URL regex hits the new run

    local bin; bin="$(default_field cloudflared_binary)"

    info "starting cloudflared tunnel for :$port"
    nohup "$bin" tunnel --no-autoupdate --url "http://localhost:$port" \
        > "$logf" 2>&1 &
    local pid=$!
    echo "$pid" > "$pidfile"

    # wait for URL
    local i url
    for i in $(seq 1 60); do
        url="$(grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' "$logf" 2>/dev/null | head -1)"
        [ -n "$url" ] && break
        sleep 0.5
    done
    if [ -z "$url" ]; then
        err "tunnel did not publish a URL within 30s"
        stop_proc "$pidfile" "$marker"
        return 1
    fi
    echo "$url" > "bots/$slug/tunnel.url"
    ok "tunnel URL $url"
}

stop_proc() {
    local pidfile="$1" marker="$2"
    [ -s "$pidfile" ] || return 0
    local pid; pid="$(cat "$pidfile")"
    if ps -p "$pid" -o command= 2>/dev/null | grep -qF -- "$marker"; then
        kill "$pid" 2>/dev/null
        local i
        for i in 1 2 3 4 5; do
            kill -0 "$pid" 2>/dev/null || break
            sleep 0.2
        done
        kill -9 "$pid" 2>/dev/null || true
    fi
    rm -f "$pidfile"
}

stop_container() {
    local name="$1" cidfile="$2"
    docker rm -f "$name" >/dev/null 2>&1 || true
    rm -f "$cidfile"
}

# ---------- subcommand: up ----------
up_one() {
    local slug="$1"
    [ -d "bots/$slug" ] || mkdir -p "bots/$slug/logs"
    rm -f "bots/$slug/last-error"

    local env_file workdir agent port token
    env_file="$(field "$slug" env_file)"
    workdir="$(field "$slug" working_dir)"
    agent="$(field "$slug" agent)"
    [ -f "$env_file" ] || { err "$slug: env file missing: $env_file"; return 1; }
    [ -d "$workdir" ]   || { err "$slug: working_dir missing: $workdir"; return 1; }
    agent_command "$agent" >/dev/null || { err "$slug: unknown agent: $agent"; return 1; }

    port="$(allocate_port_if_needed "$slug")" || return 1

    # validate the env file exposes the required vars
    set -a; . "$env_file"; set +a
    for v in TELEGRAM_BOT_TOKEN TELEGRAM_SECRET_TOKEN GATEWAY_WS_TOKEN; do
        [ -n "${!v:-}" ] || { err "$slug: $v missing in $env_file"; return 1; }
    done
    token="$TELEGRAM_BOT_TOKEN"

    render_config "$slug" "$port"

    info "${C_BLU}[$slug]${C_RST} agent=$agent dir=$workdir port=$port"

    if ! start_gateway "$slug" "$port"; then
        echo "gateway start failed" > "bots/$slug/last-error"
        return 1
    fi
    if ! start_openab "$slug"; then
        echo "openab start failed" > "bots/$slug/last-error"
        stop_container "openab-gw-$slug" "bots/$slug/gateway.cid"
        return 1
    fi
    if ! start_tunnel "$slug" "$port"; then
        echo "tunnel start failed" > "bots/$slug/last-error"
        stop_proc "bots/$slug/openab.pid" "--config bots/$slug/config.toml"
        stop_container "openab-gw-$slug" "bots/$slug/gateway.cid"
        return 1
    fi
    local url; url="$(cat "bots/$slug/tunnel.url")"

    info "registering webhook"
    if ! tg_set_webhook "$token" "$TELEGRAM_SECRET_TOKEN" "$url"; then
        echo "setWebhook failed" > "bots/$slug/last-error"
        err "setWebhook failed — bot is up but Telegram side is broken"
        return 1
    fi
    echo "$url/webhook/telegram" > "bots/$slug/webhook.url"

    # un-export secrets so they don't leak into subsequent slugs in a loop
    unset TELEGRAM_BOT_TOKEN TELEGRAM_BOT_USERNAME TELEGRAM_SECRET_TOKEN GATEWAY_WS_TOKEN

    ok "${C_GRN}[$slug] up${C_RST}"
}

cmd_up() {
    local target="${1:-}"
    if [ -n "$target" ]; then
        slug_exists "$target" || { err "no such slug: $target"; exit 1; }
        up_one "$target"
        return $?
    fi
    local s rc=0
    for s in $(slugs_all); do
        up_one "$s" || rc=1
        echo
    done
    return $rc
}

# ---------- subcommand: down ----------
down_one() {
    local slug="$1"
    info "${C_BLU}[$slug]${C_RST} stopping"
    local env_file token
    env_file="$(field "$slug" env_file)"
    if [ -f "$env_file" ]; then
        set -a; . "$env_file"; set +a
        token="${TELEGRAM_BOT_TOKEN:-}"
        if [ -n "$token" ]; then
            tg_delete_webhook "$token" 2>/dev/null || true
        fi
        unset TELEGRAM_BOT_TOKEN TELEGRAM_BOT_USERNAME TELEGRAM_SECRET_TOKEN GATEWAY_WS_TOKEN
    fi
    stop_proc      "bots/$slug/tunnel.pid"  "--url http://localhost"
    stop_proc      "bots/$slug/openab.pid"  "--config bots/$slug/config.toml"
    stop_container "openab-gw-$slug"        "bots/$slug/gateway.cid"
    rm -f "bots/$slug/tunnel.url" "bots/$slug/webhook.url"
    ok "${C_GRN}[$slug] down${C_RST}"
}

cmd_down() {
    local target="${1:-}"
    if [ -n "$target" ]; then
        slug_exists "$target" || { err "no such slug: $target"; exit 1; }
        down_one "$target"
        return $?
    fi
    local s
    for s in $(slugs_all); do
        down_one "$s"
    done
}

# ---------- subcommand: status ----------
cmd_status() {
    printf '%-14s %-9s %-30s %-6s %-9s %-10s %-50s %s\n' \
        SLUG AGENT WORKING_DIR PORT GATEWAY OPENAB TUNNEL_URL WEBHOOK_OK
    printf '%-14s %-9s %-30s %-6s %-9s %-10s %-50s %s\n' \
        ------ ----- ----------- ---- ------- ------ ---------- ----------
    local slug
    for slug in $(slugs_all); do
        local agent dir port=
        agent="$(field "$slug" agent)"
        dir="$(field "$slug" working_dir)"
        port="$(field "$slug" port)"
        [ -z "$port" ] || [ "$port" = None ] && port='?'
        local gw_state; gw_state="$(container_state "openab-gw-$slug")"
        local ob_state="dead"
        if is_alive "bots/$slug/openab.pid" "--config bots/$slug/config.toml"; then
            ob_state="pid:$(cat "bots/$slug/openab.pid")"
        fi
        local turl="-"; [ -s "bots/$slug/tunnel.url" ] && turl="$(cat "bots/$slug/tunnel.url")"
        local wh_ok="-"
        if [ -s "bots/$slug/webhook.url" ] && [ -f "$(field "$slug" env_file)" ]; then
            local env_file; env_file="$(field "$slug" env_file)"
            local token; token="$(awk -F= '/^TELEGRAM_BOT_TOKEN=/{print $2}' "$env_file")"
            local remote; remote="$(tg_webhook_info "$token")"
            local local_url; local_url="$(cat "bots/$slug/webhook.url")"
            if [ "$remote" = "$local_url" ]; then wh_ok="yes"; else wh_ok="MISMATCH"; fi
        fi
        printf '%-14s %-9s %-30s %-6s %-9s %-10s %-50s %s\n' \
            "$slug" "$agent" "${dir:0:30}" "$port" "$gw_state" "$ob_state" "${turl:0:50}" "$wh_ok"
        if [ -s "bots/$slug/last-error" ]; then
            printf '  %slast-error:%s %s\n' "$C_YLW" "$C_RST" "$(cat "bots/$slug/last-error")"
        fi
    done
}

# ---------- subcommand: logs ----------
cmd_logs() {
    local slug="${1:-}" which="${2:-openab}"
    [ -n "$slug" ] || { err "usage: $0 logs <slug> [openab|gateway|tunnel]"; exit 1; }
    slug_exists "$slug" || { err "no such slug: $slug"; exit 1; }
    case "$which" in
        openab|tunnel) exec tail -f "bots/$slug/logs/$which.log" ;;
        gateway)       exec docker logs -f "openab-gw-$slug" ;;
        *) err "which: openab|gateway|tunnel"; exit 1 ;;
    esac
}

# ---------- subcommand: rotate-webhook ----------
cmd_rotate_webhook() {
    local slug="${1:-}"
    [ -n "$slug" ] || { err "usage: $0 rotate-webhook <slug>"; exit 1; }
    slug_exists "$slug" || { err "no such slug: $slug"; exit 1; }

    local env_file port
    env_file="$(field "$slug" env_file)"
    set -a; . "$env_file"; set +a
    port="$(allocate_port_if_needed "$slug")" || return 1

    stop_proc "bots/$slug/tunnel.pid" "--url http://localhost"
    rm -f "bots/$slug/tunnel.url"
    start_tunnel "$slug" "$port" || return 1
    local url; url="$(cat "bots/$slug/tunnel.url")"
    info "re-registering webhook"
    tg_set_webhook "$TELEGRAM_BOT_TOKEN" "$TELEGRAM_SECRET_TOKEN" "$url" \
        && ok "webhook rotated to $url" \
        || { err "setWebhook failed"; return 1; }
    echo "$url/webhook/telegram" > "bots/$slug/webhook.url"
    unset TELEGRAM_BOT_TOKEN TELEGRAM_BOT_USERNAME TELEGRAM_SECRET_TOKEN GATEWAY_WS_TOKEN
}

# ---------- subcommand: switch ----------
cmd_switch() {
    local slug="${1:-}" new_agent="${2:-}"
    [ -n "$slug" ] && [ -n "$new_agent" ] || { err "usage: $0 switch <slug> <agent>"; exit 1; }
    slug_exists "$slug" || { err "no such slug: $slug"; exit 1; }
    agent_command "$new_agent" >/dev/null || { err "unknown agent: $new_agent"; exit 1; }

    toml_set_agent "$slug" "$new_agent"
    info "agent for $slug → $new_agent; restarting"
    down_one "$slug"
    up_one "$slug"
}

# ---------- subcommand: add ----------
cmd_add() {
    cat <<'BANNER'

  ╭─────────────────────────────────────────────────────────────╮
  │  Adding a new Telegram bot                                  │
  │                                                              │
  │  Before continuing, create the bot in Telegram:              │
  │    1. Open @BotFather → /newbot                              │
  │    2. Pick a name and username (must end in 'bot')           │
  │    3. Copy the HTTP API token BotFather replies with         │
  │    4. /setprivacy → Disable (for groups; harmless for DMs)   │
  │                                                              │
  ╰─────────────────────────────────────────────────────────────╯

BANNER
    local slug agent workdir bot_username allowed_users token
    while :; do
        read -r -p "slug (kebab-case, [a-z0-9-]): " slug
        [[ "$slug" =~ ^[a-z0-9-]+$ ]] || { warn "invalid slug"; continue; }
        slug_exists "$slug" && { warn "slug already exists"; continue; } || true
        break
    done
    while :; do
        read -r -p "agent (claude|codex|copilot|kiro|gemini|opencode): " agent
        agent_command "$agent" >/dev/null && break
        warn "unknown agent"
    done
    while :; do
        read -r -p "working_dir (absolute path): " workdir
        [ -d "$workdir" ] && break
        warn "not a directory"
    done
    read -r -p "bot_username (without @): " bot_username
    read -r -p "your Telegram user id (numeric): " allowed_users
    read -r -s -p "bot HTTP API token: " token
    printf '\n'

    mkdir -p "bots/$slug/logs"
    local env_file="bots/$slug/env" secret ws_token
    secret="$(openssl rand -hex 24)"
    ws_token="$(openssl rand -hex 24)"
    umask 077
    cat > "$env_file" <<EOF
TELEGRAM_BOT_TOKEN=$token
TELEGRAM_BOT_USERNAME=$bot_username
TELEGRAM_SECRET_TOKEN=$secret
GATEWAY_WS_TOKEN=$ws_token
EOF
    umask 022
    chmod 600 "$env_file"

    toml_append_bot "$slug" "$agent" "$workdir" "$bot_username" "$allowed_users" "$env_file"

    ok "$slug added. Start it with:  ./bots.sh up $slug"
}

# ---------- dispatch ----------
case "${1:-}" in
    up)              shift; cmd_up "$@" ;;
    down)            shift; cmd_down "$@" ;;
    status)          shift; cmd_status "$@" ;;
    logs)            shift; cmd_logs "$@" ;;
    add)             shift; cmd_add "$@" ;;
    rotate-webhook)  shift; cmd_rotate_webhook "$@" ;;
    switch)          shift; cmd_switch "$@" ;;
    ""|help|-h|--help)
        sed -n '2,11p' "$0" | sed 's/^# //; s/^#//'
        ;;
    *) err "unknown subcommand: $1"; exit 1 ;;
esac
