# hotaisle-deployer

Bash scripts that rent an AMD MI300X GPU VM on [HotAisle](https://hotaisle.xyz), serve one or more
models on it with **Ollama** or **vLLM** (OpenAI-compatible API), and delete the VM when you're done.

It is the HotAisle provider adapter for `ai-gateway` (the hub that lists AI providers with their
attributes: local, private, cost, capabilities). It works fine on its own too.

> **Costs money.** A 1× MI300X VM is billed while it exists (about $2–3/hr as of 2026-11; check
> HotAisle's pricing). Always run `./destroy_vm.sh` when you're done.

## Scripts

| Script | Runs where | What it does |
|---|---|---|
| `deploy_and_run.sh` | your machine | Provisions a VM (unless you pass an IP), uploads the scripts below, runs them, prints the endpoint and timings |
| `destroy_vm.sh` | your machine | Deletes a VM by name (default: the last one, from `~/.hotaisle_last_vm`) |
| `gpu.sh` | your machine | Lifecycle contract for `ai-gateway`'s gpu-meter: `up` / `status` / `down` / `record` (see below) |
| `idle_stop.sh` | your machine (cron) | Deletes VMs that are idle, never came up, or hit the hour cap |
| `secure-net.sh` | the VM | Joins the VM to your tailnet and turns on ufw (skipped with `--public`) |
| `startup-ollama.sh` | the VM | Docker + `ollama/ollama:rocm`, pulls the model(s), one port |
| `startup-vllm.sh` | the VM | Docker + `vllm/vllm-openai-rocm`, one container per model on ports PORT, PORT+1, … |
| `Dockerfile.vllm-rocm-gemma4-hotfix` | a Docker host | vLLM ROCm image with a one-line fix for Gemma 4 checkpoints (`embed_tokens.biases`) |

## Quick start

```bash
export HOTAISLE_TEAM_NAME="your-team"
export HOTAISLE_TOKEN="your-api-token"
export TS_AUTHKEY="tskey-auth-..."   # ephemeral, pre-authorized Tailscale key (e.g. tag:gpu)

# Ollama, default model gpt-oss:120b
./deploy_and_run.sh --backend ollama

# vLLM, a Hugging Face model
./deploy_and_run.sh --backend vllm --model Qwen/Qwen2.5-72B-Instruct

# Deploy to a VM you already have
./deploy_and_run.sh --backend ollama --model llama3.2:3b <GPU_IP>

# A 2x MI300X VM rented in the HotAisle admin: both GPUs, and idle auto-stop covers it
TS_HOSTNAME=gpu-hotaisle ./deploy_and_run.sh --backend vllm --model Qwen/Qwen3.5-122B-A10B-FP8 \
  --vllm-tp 2 --vllm-extra-args '--mm-encoder-tp-mode data' --adopt <vm-name> <GPU_IP>

# Done: delete the VM (stops billing)
./destroy_vm.sh
```

At the end it prints the endpoint, e.g. `http://gpu-hotaisle-<vm>:8000/v1`. Any non-empty API key works.

## Network: tailnet only by default

The model API has no authentication of its own. So by default the VM joins your
[Tailscale](https://tailscale.com) tailnet and the API ports are published **on the tailnet IP only**;
the public IP only has SSH open. `deploy_and_run.sh` refuses to start without `TS_AUTHKEY`.

- Use an **ephemeral** auth key, so the machine leaves the tailnet when the VM is deleted, and a tag
  (e.g. `tag:gpu`) so your tailnet ACL can decide which of your machines may reach it.
- `TS_HOSTNAME` sets the machine name (default `gpu-hotaisle-<vm-name>`).
- `--public` skips all of this and publishes on every interface with no auth. Anyone who finds the IP
  can use the GPU and read prompts. Only for throwaway tests.
- Secrets (`TS_AUTHKEY`, `--hf-token`) are sent in a mode-600 env file that the VM deletes right after
  reading it. They never appear on the SSH command line.

## Timeouts

`deploy_and_run.sh` gives up when the VM doesn't accept SSH within `SSH_TIMEOUT` (default 600 s) or the remote
setup (image and model pulls included) doesn't finish within `STARTUP_TIMEOUT` (default 3600 s). It exits
non-zero and prints the `destroy_vm.sh` line for the VM, which is still billing; `idle_stop.sh` also deletes it
once it counts as never up. Raise `STARTUP_TIMEOUT` for very large models.

After the setup it waits until every model API answers `/v1/models` from your machine (over the tailnet name,
or the public IP with `--public`), up to `READY_TIMEOUT` (default 2700 s), and only then prints "Ready". vLLM
loads weights after the setup script returns, so this wait is where large models spend their time.

## Idle auto-stop

`idle_stop.sh` runs from cron on your machine every 5 minutes and deletes a VM that `deploy_and_run.sh`
created when:

- nothing used the API for `IDLE_MINUTES` (default 30): vLLM's request counter in `/metrics`, or Ollama
  having a model loaded (`/api/ps`; Ollama unloads 5 minutes after the last request);
- the API never came up within `BOOT_GRACE_MINUTES` (default 90);
- the VM is `MAX_HOURS` old (default 4), busy or not. A voice line warns 15 minutes before.

It never deletes inside HotAisle's minimum reservation, and it never deletes VMs it didn't record (it
announces those once instead). Each stop is announced through local NATS. It reads only counters over the
tailnet, never prompts. It needs your machine on and online; a VM left running while it's off keeps billing.

```bash
*/5 * * * * ~/dev/github/dalew75/hotaisle-deployer/idle_stop.sh >/dev/null 2>&1   # crontab -e
./idle_stop.sh --status     # recorded VMs, age, idle time
./idle_stop.sh --dry-run    # what it would do now
```

Log: `~/.local/state/hotaisle-deployer/idle-stop.log`. Records: `~/.local/state/hotaisle-deployer/vms/`.

## Options (`deploy_and_run.sh`)

| Option | Meaning |
|---|---|
| `--backend ollama\|vllm` | Required |
| `--model a,b` | Ollama tags or Hugging Face IDs, comma-separated. Defaults: `gpt-oss:120b` / `Qwen/Qwen2.5-VL-72B-Instruct` |
| `--port N` | Starting port (default 8000) |
| `--public` | No Tailscale; publish on the public IP (no auth) |
| `--hf-token T` | Hugging Face token for gated models (vLLM) |
| `--vllm-max-model-len N` | Context length (default 131072) |
| `--vllm-trust-remote-code` / `--no-vllm-trust-remote-code` | Default on |
| `--vllm-no-qwen-tool-stack` | Drop the Qwen3 reasoning/tool parser flags (for non-Qwen models) |
| `--vllm-disable-reasoning` | `enable_thinking: false` in the chat template |
| `--vllm-image ref` | Docker image (default `vllm/vllm-openai-rocm:latest`, pulled every deploy) |
| `--vllm-extra-args "…"` | Passed through last |
| `--vllm-tp N` | GPUs per model (`--tensor-parallel-size`, default 1; 2 on a 2× MI300X VM) |
| `--gpus 1\|2\|4\|8` | GPUs on the VM to create (default 1). The create spec comes from the `virtual_machines/available/` entry with that GPU count; none free: exit 4, nothing created |
| `--adopt <vm-name>` | With an IP: a VM rented elsewhere (e.g. the HotAisle admin) gets an idle-stop record and becomes `destroy_vm.sh`'s default. Its idle clock and hour cap start now |

Environment: `HOTAISLE_TEAM_NAME`, `HOTAISLE_TOKEN` (provisioning), `TS_AUTHKEY`, `TS_HOSTNAME`,
`REMOTE_USER` (default `hotaisle`), `HOTAISLE_USER_DATA_URL` (cloud-init), `NO_LOG_TERMINAL=1` (never open
a log window; also skipped without a TTY), `HOTAISLE_API` (default `https://admin.hotaisle.app/api`, for tests).
The hourly price recorded for a new VM comes from the `available/` entry if it has one, else `prices.json`
(`mi300x_per_gpu_hour` times the GPU count).

## Lifecycle contract (gpu.sh)

The same four commands, output shape and exit codes as `../digitalocean/gpu.sh`; `ai-gateway`'s gpu-meter calls it.
Credentials come from the environment or `~/.config/hotaisle/secrets.sh`.

```bash
./gpu.sh status                         # JSON array, one entry per recorded VM
./gpu.sh up mi300x-2x hotaisle Qwen/Qwen3.5-122B-A10B-FP8 -- --max-model-len 32768
./gpu.sh down <vm>                      # DELETE, waits until HotAisle no longer lists it, drops the record
./gpu.sh record <vm> [endpoint] [model] # refresh a record's endpoint / model
```

- `status` fields: `id` (VM name), `label` ("2× MI300X"), `size` (`mi300x-<n>x`), `region` (`hotaisle`),
  `priceHourly` (number or null), `createdAt` (ISO 8601), `endpoint` (`http://<tailnet name>:<port>/v1` or null),
  `model`, `status` (HotAisle's state, `gone` if the list succeeded without it, `unknown` on an API error).
  Old records without `size`/`model`/`price_hourly` get size from the API's GPU count, the rest null.
- `up <size> <region> <hf-model> [-- vllm args]`: size must be `mi300x-1x|2x|4x|8x` (region is ignored). Runs
  `deploy_and_run.sh --backend vllm --gpus N --vllm-tp N` unattended (`TS_HOSTNAME=gpu-hotaisle`, no log window,
  no prompt). Bills from the moment the VM exists: the caller asks the owner first.
- `down <vm>` only deletes VMs that have a record.
- Exit codes: 0 ok, 1 API/other error, 2 bad arguments or no record, 3 no `TS_AUTHKEY` (nothing created),
  4 that size isn't free (nothing created).
- Tests: `tests/gpu_sh_test.sh` runs against a fake API (`tests/fake_api.py`); nothing real is touched.

## VM spec requested

The spec of the `virtual_machines/available/` entry with `--gpus` GPUs (default 1; before 2026-12-01 a fixed 1× MI300X, 13 Xeon Platinum 8470 cores, 240 GB RAM, 12 TB disk).

## Notes

- Model downloads are the slow part: `gpt-oss:120b` (~65 GB) or a 70B model in full precision (~140 GB)
  can take 10–60 minutes. The spinner only says the SSH session is still open.
- With several Ollama models, they share one port; with vLLM, each model gets its own container and port.
- AMD/ROCm only. Some new models need a newer or patched vLLM image (see the Gemma 4 Dockerfile).
- Logs: `ssh hotaisle@<IP> 'docker logs -f ollama'` (or `vllm`, `vllm-<port>`). On GNOME a terminal
  opens with them automatically.

## Docs

- `AGENTS.md`: rules for coding agents working here.
- `docs/BACKLOG.md`: planned work. `docs/TIMELINE.md`: history. `SECURITY-LOG.md`: security changes.

## License

MIT, see [LICENSE](LICENSE).
