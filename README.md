# start-ai.sh

A boot-time startup script for spinning up a local AI stack on Ubuntu:

- **vLLM** — serves the LLM model via a Docker container
- **Host OpenClaw** — OpenClaw running directly on the host at port `18788`
- **NemoClaw dtx-claw** — OpenClaw running inside a NemoClaw sandbox at port `18789`

Each component is optional. The script prompts you to choose what to start, handles all port conflicts automatically, and sets everything up in the correct order.

---

## Prerequisites

The following tools must be installed and available on `PATH`:

| Tool | Purpose |
|---|---|
| `docker` | Running the vLLM container |
| `openclaw` | Host OpenClaw gateway |
| `openshell` | OpenShell CLI for NemoClaw provider management |
| `nemoclaw` | NemoClaw sandbox management |
| `node` | Required by openclaw |
| `curl` | vLLM readiness polling |
| `lsof` | Port conflict detection |
| `expect` | _(optional)_ Fully automated NemoClaw onboard prompts |

> If `expect` is not installed, the script still works — you just need to answer the `nemoclaw onboard` prompts manually. Install it with `sudo apt install expect`.

---

## First-time setup

**1. Make the script executable** (only needed once):

```bash
chmod +x start-ai.sh
```

**2. Find your vLLM Docker container ID:**

```bash
docker ps -a | grep -i vllm
```

**3. Adjust the configuration block** at the top of the script if your setup differs from the defaults:

```bash
SANDBOX_NAME="dtx-claw"       # NemoClaw sandbox name
VLLM_MODEL="gpt-oss-120b"     # Model ID served by vLLM
VLLM_PORT=8000                # Port vLLM listens on
HOST_OPENCLAW_PORT=18788      # Port for host OpenClaw
NEMOCLAW_PORT=18789           # Port for NemoClaw's OpenClaw
```

---

## Usage

```bash
./start-ai.sh <vllm-container-id> [sandbox-name]
```

| Argument | Required | Description |
|---|---|---|
| `vllm-container-id` | Yes | Docker container ID or name of your vLLM container |
| `sandbox-name` | No | NemoClaw sandbox name. Defaults to `dtx-claw` if not provided |

**Examples:**

```bash
# Use the default sandbox name (dtx-claw)
./start-ai.sh abc123def456

# Use a custom sandbox name
./start-ai.sh abc123def456 my-sandbox
```

### What happens step by step

**Phase 1 — vLLM**
The script starts your vLLM Docker container (or confirms it's already running), then polls `http://localhost:8000/v1/models` every 3 seconds until vLLM is ready — up to 120 seconds. It also auto-detects the actual model ID being served in case it differs from the configured value.

**Phase 2 — Host OpenClaw** _(prompted)_
If you answer `y`, the script:
1. Writes a systemd drop-in that overrides the `ExecStart` port to `18788` (the service file hardcodes `18789` by default — this is the fix)
2. Kills any process already on port `18788`
3. Starts `openclaw-gateway.service` and waits for it to bind the port
4. Prints the access URL

**Phase 3 — NemoClaw dtx-claw** _(prompted)_
If you answer `y`, the script:
1. Ensures port `18789` is free (kills any stale openclaw process that might have grabbed it)
2. Kills any stale OpenShell gateway on port `8080`
3. Runs `nemoclaw onboard` — you will need to answer the interactive prompts (sandbox name, provider, model, GPU, network policies)
4. Recreates the `vllm-local` provider (this is lost on every onboard)
5. Switches inference to `vllm-local` pointing at your running vLLM server
6. Connects to the sandbox and prints the dashboard URL with the auth token embedded

---

## Accessing the dashboards

| Component | URL | Notes |
|---|---|---|
| Host OpenClaw | `http://localhost:18788` | Direct browser access |
| NemoClaw OpenClaw | Printed by script after connect | Always use the token URL — never navigate to the bare port |

> **Auth lockout on NemoClaw:** If you see `unauthorized: too many failed authentication attempts`, wait 2–3 minutes and open the token URL in a fresh incognito window. Do not retry during the wait — each failed attempt resets the cooldown timer.

---

## How the port override works

The `openclaw-gateway.service` systemd unit has `--port 18789` hardcoded in its `ExecStart` line. Environment variables and the config file cannot override a CLI argument, so the script writes a systemd drop-in at:

```
~/.config/systemd/user/openclaw-gateway.service.d/port-override.conf
```

This drop-in clears the original `ExecStart` and replaces it with one using `--port 18788`. It is written fresh on every script run, so it is self-healing if accidentally deleted.

---

## Customising for a different setup

All configurable values are in the `Configuration` block at the top of the script — no need to edit anything else. If you use a different sandbox name, model, or ports, change them there.

---

## Security notes

- `OPENAI_API_KEY=dummy` is intentional — vLLM's OpenAI-compatible API requires the field but ignores the value when running locally.
- The NemoClaw dashboard auth token is generated fresh on each `nemoclaw onboard` and is only printed to your terminal — it is never stored in this script.
- Add the following to `.gitignore` if the OpenClaw config file is in the same repository, as it contains a real auth token:

```
.openclaw/openclaw.json
*.bak
```

---

## Troubleshooting

**`Docker container not found`**
Run `docker ps -a | grep -i vllm` and pass the correct container ID.

**`vLLM did not become ready within 120s`**
Check container logs: `docker logs <container-id>`. The model may still be loading — increase `VLLM_READY_TIMEOUT` in the script if needed.

**`Cannot locate openclaw/dist/index.js`**
OpenClaw is not installed globally via npm. Install it with `npm install -g openclaw`.

**`nemoclaw onboard failed`**
Port `8080` may still be in use by a previous OpenShell gateway Docker container. Run `docker ps | grep -i openshell` and stop it manually, then re-run the script.

**Host OpenClaw starts on `18789` instead of `18788`**
The drop-in may not have been applied. Check:
```bash
systemctl --user cat openclaw-gateway.service | grep ExecStart
```
It should show `--port 18788`. If not, run `systemctl --user daemon-reload` and restart the service.

**NemoClaw dashboard auth lockout**
Wait 2–3 minutes, open the token URL in a fresh incognito window. See [Accessing the dashboards](#accessing-the-dashboards).
