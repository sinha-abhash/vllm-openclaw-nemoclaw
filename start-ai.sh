#!/usr/bin/env bash
# =============================================================================
# start-ai.sh — Startup script for vLLM + Host OpenClaw + NemoClaw dtx-claw
#
# Usage:
#   ./start-ai.sh <vllm-container-id> [sandbox-name]
#
# Examples:
#   ./start-ai.sh abc123def456                  # uses default sandbox name
#   ./start-ai.sh abc123def456 my-sandbox       # uses 'my-sandbox' as sandbox name
#
# What it does:
#   1. Starts your vLLM docker container and waits until it is ready
#   2. Asks if you want to start host OpenClaw (port 18788)
#   3. Asks if you want to start NemoClaw sandbox (port 18789)
#   4. Handles all known port conflicts, service collisions, and provider setup
# =============================================================================

set -euo pipefail

# ── Configuration ─────────────────────────────────────────────────────────────
SANDBOX_NAME_DEFAULT="dtx-claw"   # used if no sandbox name passed as $2
VLLM_MODEL="gpt-oss-120b"
VLLM_PORT=8000
HOST_OPENCLAW_PORT=18788
NEMOCLAW_PORT=18789
OPENSHELL_PORT=8080
VLLM_READY_TIMEOUT=120   # seconds to wait for vLLM to become ready
VLLM_POLL_INTERVAL=3     # seconds between readiness polls
PORT_BIND_TIMEOUT=15     # seconds to wait for host openclaw to bind its port
NEMOCLAW_ONBOARD_TIMEOUT=120  # seconds to wait for nemoclaw onboard to complete

# ── Colors ────────────────────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
RESET='\033[0m'

# ── Helpers ───────────────────────────────────────────────────────────────────
info()    { echo -e "${CYAN}[INFO]${RESET}  $*"; }
ok()      { echo -e "${GREEN}[OK]${RESET}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${RESET}  $*"; }
err()     { echo -e "${RED}[ERROR]${RESET} $*" >&2; }
die()     { err "$*"; exit 1; }
section() { echo -e "\n${BOLD}━━━  $*  ━━━${RESET}"; }

ask_yn() {
    # ask_yn "Question text" → returns 0 for yes, 1 for no
    local prompt="$1"
    while true; do
        echo -en "${BOLD}${prompt} [y/N]: ${RESET}"
        read -r answer
        case "${answer,,}" in
            y|yes) return 0 ;;
            n|no|"") return 1 ;;
            *) echo "  Please answer y or n." ;;
        esac
    done
}

port_in_use() {
    # Returns 0 (true) if the port is in use
    ss -tlnp 2>/dev/null | grep -q ":$1 " || \
    lsof -i :"$1" -sTCP:LISTEN -t &>/dev/null
}

kill_port() {
    local port="$1"
    local pids
    pids=$(lsof -t -i :"$port" 2>/dev/null || true)
    if [[ -n "$pids" ]]; then
        info "Killing process(es) on port $port: $pids"
        # shellcheck disable=SC2086
        kill -TERM $pids 2>/dev/null || true
        sleep 1
        pids=$(lsof -t -i :"$port" 2>/dev/null || true)
        if [[ -n "$pids" ]]; then
            # shellcheck disable=SC2086
            kill -9 $pids 2>/dev/null || true
            sleep 1
        fi
    fi
}

wait_for_port_bind() {
    # Wait until a port appears as LISTEN (for startup confirmation)
    local port="$1"
    local timeout="$2"
    local elapsed=0
    while ! port_in_use "$port"; do
        if (( elapsed >= timeout )); then
            return 1
        fi
        sleep 1
        (( elapsed++ ))
    done
    return 0
}

require_cmd() {
    command -v "$1" &>/dev/null || die "Required command not found: $1 — is it installed and on PATH?"
}

# ── Argument check ────────────────────────────────────────────────────────────
if [[ $# -lt 1 ]]; then
    die "Missing vLLM container ID.\nUsage: $0 <vllm-container-id> [sandbox-name]"
fi
VLLM_CONTAINER_ID="$1"
SANDBOX_NAME="${2:-$SANDBOX_NAME_DEFAULT}"
readonly SANDBOX_NAME

# ── Preflight ─────────────────────────────────────────────────────────────────
section "Preflight checks"
require_cmd docker
require_cmd openclaw
require_cmd openshell
require_cmd nemoclaw
require_cmd curl
require_cmd lsof
ok "All required commands found"

# Verify the container exists
if ! docker inspect "$VLLM_CONTAINER_ID" &>/dev/null; then
    die "Docker container '$VLLM_CONTAINER_ID' not found. Check the ID and try again."
fi
ok "vLLM container '$VLLM_CONTAINER_ID' exists"

# ═════════════════════════════════════════════════════════════════════════════
# PHASE 1 — vLLM
# ═════════════════════════════════════════════════════════════════════════════
section "Phase 1 — Starting vLLM container"

container_status=$(docker inspect -f '{{.State.Status}}' "$VLLM_CONTAINER_ID")
if [[ "$container_status" == "running" ]]; then
    ok "vLLM container is already running"
else
    info "Container status: $container_status — starting it now..."
    docker start "$VLLM_CONTAINER_ID" || die "Failed to start vLLM container"
    ok "Container start command issued"
fi

info "Waiting for vLLM to be ready on port $VLLM_PORT (timeout: ${VLLM_READY_TIMEOUT}s)..."
elapsed=0
vllm_ready=false
while (( elapsed < VLLM_READY_TIMEOUT )); do
    http_code=$(curl -s -o /dev/null -w "%{http_code}" \
        "http://localhost:${VLLM_PORT}/v1/models" 2>/dev/null || echo "000")
    if [[ "$http_code" == "200" ]]; then
        vllm_ready=true
        break
    fi
    echo -n "."
    sleep "$VLLM_POLL_INTERVAL"
    (( elapsed += VLLM_POLL_INTERVAL ))
done
echo ""

if ! $vllm_ready; then
    die "vLLM did not become ready within ${VLLM_READY_TIMEOUT}s. Check: docker logs $VLLM_CONTAINER_ID"
fi

# Confirm the model name matches what we expect
actual_model=$(curl -s "http://localhost:${VLLM_PORT}/v1/models" | \
    grep -o '"id":"[^"]*"' | head -1 | sed 's/"id":"//;s/"//')
ok "vLLM ready — serving model: ${actual_model:-unknown}"

if [[ -n "$actual_model" && "$actual_model" != "$VLLM_MODEL" ]]; then
    warn "Model ID from vLLM ('$actual_model') differs from configured VLLM_MODEL ('$VLLM_MODEL')"
    warn "Using actual model ID from vLLM: $actual_model"
    VLLM_MODEL="$actual_model"
fi

# ═════════════════════════════════════════════════════════════════════════════
# PHASE 2 — Host OpenClaw (port 18788)
# ═════════════════════════════════════════════════════════════════════════════
section "Phase 2 — Host OpenClaw (port $HOST_OPENCLAW_PORT)"

START_HOST_OPENCLAW=false
if ask_yn "Start host OpenClaw on port $HOST_OPENCLAW_PORT?"; then
    START_HOST_OPENCLAW=true
fi

if $START_HOST_OPENCLAW; then
    # ── Step 2a: Write systemd drop-in to force port 18788 ───────────────────
    # The openclaw-gateway.service has --port 18789 hardcoded in ExecStart.
    # Neither env vars nor config file can override a CLI argument — so we
    # must replace ExecStart entirely via a drop-in. The empty ExecStart= line
    # clears the inherited value before setting the new one (systemd requirement).
    info "Writing systemd drop-in to override ExecStart port to $HOST_OPENCLAW_PORT..."

    # Detect the openclaw index.js path dynamically in case npm prefix changes
    OPENCLAW_INDEX=$(node -e "require.resolve('openclaw/dist/index.js')" 2>/dev/null || true)
    if [[ -z "$OPENCLAW_INDEX" ]]; then
        OPENCLAW_INDEX=$(find "$HOME/.npm-global/lib" -name "index.js" \
            -path "*/openclaw/dist/*" 2>/dev/null | head -1 || true)
    fi
    if [[ -z "$OPENCLAW_INDEX" ]]; then
        die "Cannot locate openclaw/dist/index.js — is openclaw installed globally via npm?"
    fi
    ok "Found openclaw at: $OPENCLAW_INDEX"

    DROPIN_DIR="$HOME/.config/systemd/user/openclaw-gateway.service.d"
    mkdir -p "$DROPIN_DIR"
    cat > "$DROPIN_DIR/port-override.conf" << DROPIN
[Service]
Environment=OPENCLAW_GATEWAY_PORT=$HOST_OPENCLAW_PORT
ExecStart=
ExecStart=/usr/bin/node $OPENCLAW_INDEX gateway --port $HOST_OPENCLAW_PORT
DROPIN
    systemctl --user daemon-reload
    ok "Drop-in written and daemon reloaded — ExecStart overridden to port $HOST_OPENCLAW_PORT"

    # ── Step 2b: Kill anything on port 18788 ──────────────────────────────────
    if port_in_use "$HOST_OPENCLAW_PORT"; then
        warn "Port $HOST_OPENCLAW_PORT is in use — killing existing process..."
        kill_port "$HOST_OPENCLAW_PORT"
        sleep 1
        if port_in_use "$HOST_OPENCLAW_PORT"; then
            die "Could not free port $HOST_OPENCLAW_PORT — check manually with: lsof -i :$HOST_OPENCLAW_PORT"
        fi
        ok "Port $HOST_OPENCLAW_PORT is now free"
    else
        ok "Port $HOST_OPENCLAW_PORT is free"
    fi

    # ── Step 2c: Also kill port 18789 if host openclaw might grab it first ────
    # The systemd service has been disabled, but a stale process might still be there
    if port_in_use "$NEMOCLAW_PORT"; then
        warn "Port $NEMOCLAW_PORT is in use (stale host openclaw?) — checking..."
        proc_on_port=$(lsof -i :"$NEMOCLAW_PORT" -sTCP:LISTEN -c "" 2>/dev/null | awk 'NR==2{print $1}' || true)
        if [[ "$proc_on_port" == openclaw* ]]; then
            warn "Killing stale host openclaw on port $NEMOCLAW_PORT..."
            kill_port "$NEMOCLAW_PORT"
            sleep 1
        else
            info "Port $NEMOCLAW_PORT held by: ${proc_on_port:-unknown} — leaving it alone"
        fi
    fi

    # ── Step 2d: Start the systemd user service ───────────────────────────────
    info "Starting openclaw-gateway.service..."
    # Make sure it's enabled (it may have been disabled earlier)
    systemctl --user enable openclaw-gateway.service 2>/dev/null || true
    systemctl --user restart openclaw-gateway.service || \
        die "Failed to start openclaw-gateway.service"

    info "Waiting for host OpenClaw to bind port $HOST_OPENCLAW_PORT (timeout: ${PORT_BIND_TIMEOUT}s)..."
    if wait_for_port_bind "$HOST_OPENCLAW_PORT" "$PORT_BIND_TIMEOUT"; then
        ok "Host OpenClaw is listening on port $HOST_OPENCLAW_PORT"
        echo -e "  ${GREEN}→ Access at: http://localhost:${HOST_OPENCLAW_PORT}${RESET}"
    else
        warn "Host OpenClaw did not bind port $HOST_OPENCLAW_PORT within ${PORT_BIND_TIMEOUT}s"
        warn "It may have started on a different port. Check: lsof -i :$HOST_OPENCLAW_PORT"
    fi
fi

# ═════════════════════════════════════════════════════════════════════════════
# PHASE 3 — NemoClaw dtx-claw (port 18789)
# ═════════════════════════════════════════════════════════════════════════════
section "Phase 3 — NemoClaw '$SANDBOX_NAME' (port $NEMOCLAW_PORT)"

START_NEMOCLAW=false
if ask_yn "Start NemoClaw '$SANDBOX_NAME' on port $NEMOCLAW_PORT?"; then
    START_NEMOCLAW=true
fi

if $START_NEMOCLAW; then
    # ── Step 3a: Make sure host openclaw is NOT on port 18789 ─────────────────
    if $START_HOST_OPENCLAW; then
        info "Waiting for host OpenClaw to fully settle before starting NemoClaw..."
        sleep 3
        if port_in_use "$NEMOCLAW_PORT"; then
            warn "Something is on port $NEMOCLAW_PORT (needed by NemoClaw) — killing it..."
            kill_port "$NEMOCLAW_PORT"
            sleep 1
            if port_in_use "$NEMOCLAW_PORT"; then
                die "Could not free port $NEMOCLAW_PORT for NemoClaw. Aborting."
            fi
            ok "Port $NEMOCLAW_PORT is now free for NemoClaw"
        fi
    fi

    # Disable host openclaw service so it can't auto-revive and steal the port
    if systemctl --user is-enabled openclaw-gateway.service &>/dev/null; then
        if ! $START_HOST_OPENCLAW; then
            # Only disable if we are NOT also starting host openclaw
            info "Disabling openclaw-gateway.service to prevent port $NEMOCLAW_PORT conflict..."
            systemctl --user stop openclaw-gateway.service 2>/dev/null || true
            systemctl --user disable openclaw-gateway.service 2>/dev/null || true
        fi
    fi

    # ── Step 3b: Kill any stale openshell gateway on port 8080 ────────────────
    if port_in_use "$OPENSHELL_PORT"; then
        warn "Port $OPENSHELL_PORT is in use — killing stale openshell gateway..."
        kill_port "$OPENSHELL_PORT"
        # Also stop via docker in case it's a container
        docker ps --format '{{.ID}} {{.Image}}' | grep -i openshell | awk '{print $1}' | \
            xargs -r docker stop 2>/dev/null || true
        sleep 2
        if port_in_use "$OPENSHELL_PORT"; then
            die "Could not free port $OPENSHELL_PORT — nemoclaw onboard will fail"
        fi
        ok "Port $OPENSHELL_PORT is now free"
    else
        ok "Port $OPENSHELL_PORT is free"
    fi

    # ── Step 3c: Run nemoclaw onboard with auto-answers ───────────────────────
    info "Running nemoclaw onboard (sandbox: $SANDBOX_NAME, auto-answering recreate prompt)..."
    info "You will still need to answer the interactive prompts (provider, model, GPU, policies)."
    echo ""
    echo -e "${YELLOW}  When asked for sandbox name, enter: ${BOLD}${SANDBOX_NAME}${RESET}"
    echo -e "${YELLOW}  When asked 'Recreate?', the script will auto-answer 'y'${RESET}"
    echo -e "${YELLOW}  For inference provider: choose any (we switch to vllm-local after)${RESET}"
    echo -e "${YELLOW}  For network policies: select at minimum npm and pypi${RESET}"
    echo ""

    # Use expect if available for fully automated onboard, otherwise use a
    # pipe-based approach for the recreate prompt only
    if command -v expect &>/dev/null; then
        expect -c "
            set timeout $NEMOCLAW_ONBOARD_TIMEOUT
            spawn nemoclaw onboard
            expect {
                \"Sandbox name\" { send \"$SANDBOX_NAME\r\"; exp_continue }
                \"Recreate?\"    { send \"y\r\"; exp_continue }
                eof
            }
        " || die "nemoclaw onboard failed"
    else
        # Without expect: user handles interactive prompts; we only inject 'y' for recreate
        # by piping — this works if the recreate question is the only yes/no in the flow
        warn "  'expect' not found — you must manually type sandbox name and answer prompts."
        warn "  When asked 'Recreate? [y/N]', type: y"
        nemoclaw onboard || die "nemoclaw onboard failed"
    fi
    ok "nemoclaw onboard completed"

    # ── Step 3d: Recreate vllm-local provider ─────────────────────────────────
    info "Recreating vllm-local provider (lost on every onboard)..."
    # Delete if it already exists to avoid duplicate error (ignore failure if not found)
    openshell provider delete vllm-local 2>/dev/null || true
    openshell provider create \
        --name vllm-local \
        --type openai \
        --credential OPENAI_API_KEY=dummy \
        --config OPENAI_BASE_URL=http://host.openshell.internal:${VLLM_PORT}/v1 \
        || die "Failed to create vllm-local provider"
    ok "vllm-local provider created"

    # ── Step 3e: Switch inference to vllm-local ───────────────────────────────
    info "Switching inference to vllm-local / $VLLM_MODEL ..."
    openshell inference set --provider vllm-local --model "$VLLM_MODEL" \
        || die "Failed to set inference provider. Is vLLM actually serving model '$VLLM_MODEL'?"
    ok "Inference set to vllm-local / $VLLM_MODEL"

    # ── Step 3f: Connect to sandbox and grab dashboard URL ────────────────────
    info "Connecting to sandbox '$SANDBOX_NAME'..."
    info "The dashboard URL with auth token will be printed below."
    echo ""

    # Connect in background and capture output, then print dashboard URL
    # nemoclaw connect opens an interactive shell — we run it detached
    # and separately get the dashboard URL via a short-lived inner command
    nemoclaw "$SANDBOX_NAME" connect &
    SANDBOX_PID=$!
    sleep 5  # give sandbox shell time to initialise

    # Get the dashboard URL by running openclaw inside the sandbox
    # nemoclaw exec is not available, so we use openshell sandbox exec
    dashboard_url=""
    if openshell sandbox exec "$SANDBOX_NAME" -- openclaw dashboard --no-open 2>/dev/null; then
        true  # already printed by the command above
    else
        # Fallback: user needs to get it manually from inside the sandbox shell
        echo ""
        warn "Could not auto-retrieve dashboard URL."
        warn "In the sandbox shell that just opened, run:"
        warn "  openclaw dashboard --no-open"
        warn "Then paste the printed URL into a fresh browser window."
    fi

    echo ""
    ok "NemoClaw sandbox '$SANDBOX_NAME' is running (PID $SANDBOX_PID)"
    echo -e "  ${YELLOW}→ If auth lockout occurs: wait 2-3 min, use fresh incognito window${RESET}"
    echo -e "  ${YELLOW}→ Never navigate to http://localhost:$NEMOCLAW_PORT directly — always use the token URL${RESET}"
fi

# ═════════════════════════════════════════════════════════════════════════════
# Summary
# ═════════════════════════════════════════════════════════════════════════════
section "Startup summary"

echo -e "  vLLM container     : ${GREEN}running${RESET} (model: $VLLM_MODEL, port: $VLLM_PORT)"
if $START_HOST_OPENCLAW; then
    echo -e "  Host OpenClaw      : ${GREEN}started${RESET} (port: $HOST_OPENCLAW_PORT)"
else
    echo -e "  Host OpenClaw      : ${YELLOW}skipped${RESET}"
fi
if $START_NEMOCLAW; then
    echo -e "  NemoClaw $SANDBOX_NAME : ${GREEN}started${RESET} (port: $NEMOCLAW_PORT)"
else
    echo -e "  NemoClaw $SANDBOX_NAME : ${YELLOW}skipped${RESET}"
fi
echo ""
