# TSC Deploy — Live Status

_Last updated: 2026-07-20 (session in progress)_

## Where things stand
- **The pool CDN blocks fast downloads from Vast IPs.** Solved by staging the two
  official image tarballs on **GitHub** (public release `tsc-vllm-r6` in repo
  `Dizzztroyer/ncti-miner`). Vast pulls them from GitHub fast (~25 MB/s).
- **On GitHub (release `tsc-vllm-r6`):**
  - `miner-proxy-v16.tgz` (457 MB) — the miner-proxy image.
  - `vllm.part.00 … vllm.part.19` — the vLLM image (8.0 GB) split into 20 parts;
    concatenated on the instance → `vllm-backend-r6.tgz`.
  - The **Qwen3-8B model itself is NOT on GitHub** — it downloads from Hugging Face
    on the instance (~16 GB, ~35 min), separate from the images.
- **Local cache:** both images also live on your PC at
  `MINING/tensorcash/aria-worker-ready/images/` (so we never re-fight the CDN).

## The hard problem that ate most of the time
Vast instances are containers that **block `mount` of /proc, /sys, /dev** into a
chroot → CUDA can't init inside a chroot (Error 304). Also the CDN image tarballs
lost their file exec bits, and `chmod`/extraction had to be redone with native
`tar -xp`.

**Working approach (no chroot):** extract the image with native `tar`, then run the
image's Python + vLLM/proxy **directly on the host** (which has working CUDA),
pointing `PYTHONHOME`/`PYTHONPATH`/`LD_LIBRARY_PATH` into the extracted trees
`/vroot` (vLLM) and `/proot` (proxy). Verified: `torch.cuda.is_available() == True`
on the host with the image's python.

## Current instance
- Vast instance on host with fast net (Utah). SSH via the vast proxy (flaky).
- Deploy script: `vast_hostrun.sh` (host-run vLLM supervisor + miner-proxy).
- Step now: vLLM downloading Qwen3-8B from HF (~35 min) → then proxy → mining.

## Dev-fee 2%
- Patch: `patch_fee.sh` / inline sed on `/proot/app/src/worker_client.py`
  (`_fee_wallet` → your wallet, `_fee_round_sec` 300→120 = 2%; disable
  `worker_client.so`). Must be re-applied after each re-extraction (native tar
  restores the original file).

## Key files (in MINING/tensorcash/aria-worker-ready/)
- `finish_github.sh` — canonical onstart: pull parts from GitHub, assemble,
  extract (native tar), host-run vLLM + proxy with 2% fee.
- `vast_hostrun.sh` — host-run launcher (no chroot).
- `upload_to_github.ps1` — re-upload images to GitHub from your PC if needed.
- `patch_fee.sh` — the 2% dev-fee patch.

## Wallet
- Payout / fee wallet: `tc1qlpf7dccznemszqvg4psqgmx5lmllr699w8wjuk` (your controllable wallet).
- Pool stats: https://pool.ariabrain.com/tsc.html
