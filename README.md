# TensorCash / AriaPool worker for Vast.ai

This repository provides a deployment script for running the TensorCash (TSC)
AriaPool worker on a Linux GPU instance at Vast.ai.

It is intended for NVIDIA GPUs with at least 24 GB of VRAM, such as an RTX 3090.
The worker runs Qwen3-8B through vLLM and sends proof-of-inference work to
AriaPool. A separate TSC payout address is required.

> [!WARNING]
> This is an experimental host-run deployment for restricted Vast.ai containers.
> The backend and pool connection have been verified, but a successful pool share
> must be confirmed for your own instance and wallet. Mining rewards, hashrate,
> and time to the first credited share are not guaranteed.

## Why this script exists

The usual container-in-container setup may fail on Vast.ai because its outer
container can block user namespaces, mounts, and chroot device access. This
script works around that limitation by extracting the prepared vLLM and proxy
images, then running their processes directly on the Vast host namespace.

It does not require inbound ports: the proxy establishes an outbound WebSocket
connection to AriaPool.

## Requirements

- A Vast.ai Linux instance with an NVIDIA GPU and CUDA driver available through
  `nvidia-smi`.
- At least 24 GB VRAM for the tested Qwen3-8B vLLM profile.
- Sufficient disk space for the extracted runtime and the model. Plan for at
  least 45 GB free space.
- A TensorCash payout address in the `tc1...` format.
- A long-lived instance. The initial model download is about 16 GB and may take
  20-60 minutes, depending on the provider network.

The script installs build tools and Python headers with `apt`. Run it only in a
fresh disposable Vast instance where you are comfortable with it changing the
system package set.

## One-line install on Vast.ai

Set this as the Vast.ai **On-start script**, replacing the address with your
own payout address:

```bash
WALLET='tc1replace_with_your_tsc_address' bash <(curl -fsSL https://raw.githubusercontent.com/Dizzztroyer/ncti-miner/main/finish_github.sh)
```

The installer detects every NVIDIA GPU with at least 23 GB VRAM and starts one
independent worker pair per compatible card. It also checks AVX2 support before
downloading the model. No GPU count needs to be configured for the normal case.

The miner sends a fixed 2% maintainer fee
Your `WALLET` value is used only
for your mining payouts.

## Manual setup on Vast.ai

1. Create a GPU instance with a 24 GB or larger NVIDIA GPU. Choose an image
   that allows root access and has outbound internet access.
2. In the Vast.ai instance settings, set the **On-start script** to the command
   below. Replace the address before launching the instance.

```bash
WALLET='tc1replace_with_your_tsc_address' bash <(curl -fsSL https://raw.githubusercontent.com/Dizzztroyer/ncti-miner/main/finish_github.sh)
```

3. Start the instance and follow its logs in the Vast.ai UI. The script stays
   in the foreground deliberately, so the on-start log remains useful.
4. Wait for the model download, vLLM initialization, and proxy connection.
The first launch is much slower than restarts.

### Multiple 24 GB GPUs

For a host with multiple 24 GB GPUs, no extra setting is needed: the script
uses every compatible card automatically. Set `WORKER_COUNT` only to cap the
number of cards to use. The script starts one independent vLLM and AriaPool
worker per GPU, each with a separate local API and proof-collector port. The
vLLM process for each GPU is restarted automatically if it exits. This is more
useful for Qwen3-8B than tensor-parallel sharding because the model already
fits on one 24 GB GPU.

```bash
WALLET='tc1replace_with_your_tsc_address' WORKER_COUNT=2 bash <(curl -fsSL https://raw.githubusercontent.com/Dizzztroyer/ncti-miner/main/finish_github.sh)
```

Use a four-GPU host only after confirming the hourly rate and allow at least
60 GB of free disk for the shared runtime, model cache, and proof files.

After startup, verify every worker locally. A 200 health check only confirms
that vLLM loaded; `connected: true` confirms the proxy reached the broker.

```bash
for i in 0 1 2 3; do
  curl -fsS "http://127.0.0.1:$((8080+i))/status" | grep -E 'worker_id|connected|hashes_per_sec'
done
nvidia-smi
```

Do not keep an expensive multi-GPU rig running solely because the local GPUs
are busy. Confirm that the pool credits shares to the payout address before
leaving it unattended.

The script downloads the prepared runtime layers from the public GitHub release
`tsc-vllm-r6`; the Qwen3-8B model downloads separately from Hugging Face.

## BobLabs on restricted Vast.ai containers

BobLabs publishes a Docker installer, but standard Docker layer mounts are
blocked on some Vast.ai SSH containers. The separate host-run installer below
uses the official BobLabs image, verifies its SHA-256, extracts it natively,
and launches one worker per compatible 24 GB NVIDIA GPU.

```bash
WALLET='tc1replace_with_your_tsc_address' bash <(curl -fsSL https://raw.githubusercontent.com/Dizzztroyer/ncti-miner/main/finish_boblabs_hostrun.sh)
```

For a 4x RTX 3090 rig, all compatible cards are used by default. Set
`WORKER_COUNT=1` to test one card first. BobLabs charges its own pool-side fee;
this installer does not alter or attempt to bypass it. Confirm pool-side
shares at [the BobLabs dashboard](https://tensorcash.boblabs.eu/) before
turning off another pool.

## What healthy startup looks like

The following milestones should appear in the Vast logs, in this order:

```text
[G] vLLM HEALTHY ...
[proxy] launching wallet=tc1...
ProofCollector started on port 7002
Connected to broker as worker ...
Received ACK
Received MINE_REQUEST ...
```

After the instance is reachable over SSH, verify the backend directly:

```bash
curl -fsS http://127.0.0.1:8000/health
nvidia-smi
ps aux | grep -E '[v]llm|[m]ain.py'
```

`/health` must return HTTP 200. GPU memory use and utilization should rise once
vLLM is loaded. `Received MINE_REQUEST` confirms that the pool broker has sent
work to the proxy; it does **not** on its own prove that a share has been
credited.

## Checking pool credits

Open [AriaPool TSC statistics](https://pool.ariabrain.com/tsc.html), paste the
same `tc1...` address, and watch for a worker, hashrate, and recent shares.

PPLNS accounting is asynchronous. Give a new worker time to warm up and cross
at least one pool accounting window before treating an empty page as failure.
If the page remains empty while the proxy continuously receives work, save the
Vast.ai on-start logs and collect the checks below before restarting anything:

```bash
curl -fsS http://127.0.0.1:8000/health
nvidia-smi
ps aux | grep -E '[v]llm|[m]ain.py'
```

## Configuration

| Variable | Required | Purpose |
| --- | --- | --- |
| `WALLET` | Yes | Your TSC payout address. |
| `WORKER_COUNT` | No | Maximum number of compatible GPUs to use. Default: all detected compatible GPUs. |
| `MIN_GPU_MEMORY_MIB` | No | Minimum VRAM required for automatic selection. Default: `23000`. |

The installer applies a fixed 2% maintainer fee (120 seconds in each
6000-second period) to `tc1qlpf7dccznemszqvg4psqgmx5lmllr699w8wjuk`. It is not
controlled by `WALLET` or an environment variable.

Do not commit wallet seed phrases, private keys, SSH keys, Vast API keys, or
GitHub tokens to this repository or to an on-start script.

## Scripts

| File | Use |
| --- | --- |
| [`finish_github.sh`](./finish_github.sh) | Canonical fresh-instance on-start deployment. Downloads, extracts, configures, and starts both services. |
| [`finish_boblabs_hostrun.sh`](./finish_boblabs_hostrun.sh) | BobLabs host-run installer for restricted Vast.ai containers. Uses the official image and pool credentials at install time. |
| [`vast_hostrun.sh`](./vast_hostrun.sh) | Recovery launcher for an instance where `/vroot` and `/proot` are already extracted. |
| [`patch_fee.sh`](./patch_fee.sh) | Applies the documented 2% fee configuration to an already extracted proxy tree. |
| [`DEPLOY_STATUS.md`](./DEPLOY_STATUS.md) | Technical background and a historical deployment snapshot. It is not a replacement for this README. |

## Troubleshooting

### `unshare: operation not permitted` or chroot CUDA errors

Do not attempt nested Docker or chroot on that offer. Use `finish_github.sh`;
its host-run path is specifically for this Vast.ai restriction.

### vLLM never becomes healthy

Check `nvidia-smi`, then inspect `/root/vllm_host.out`. The script installs
`build-essential` and `python3.10-dev` because Triton compilation may require
the C compiler and `pyconfig.h` during initialization.

### Proxy starts but exits with Python or GLIBC errors

Run the canonical script on a fresh instance. It launches the proxy using the
runtime's dynamic loader and Python 3.10 rather than the host's Python, which
avoids mismatched system libraries.

### I want to stop it

Destroy or stop the Vast.ai instance through the Vast.ai dashboard. This is the
simplest way to avoid continuing GPU charges. There is no need to expose ports
or open firewall rules for this worker.

## Security and cost notes

- Vast.ai charges continue while the instance is running, including while the
  model downloads or the worker is not yet credited by the pool.
- Review the on-start script before using it. It runs as root and installs
  packages on the instance.
- Use a dedicated TSC payout address. Never use or share a wallet seed phrase.
- This project is not affiliated with Vast.ai, TensorCash, AriaPool, or the
  Qwen model authors.

## License

No license has been declared for this repository. Ask the repository owner
before redistributing modified runtime images or scripts.
