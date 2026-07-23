#!/usr/bin/env bash
# BobLabs TensorCash worker for restricted Vast.ai containers.
# Docker layer mounts are blocked on many Vast SSH containers, so this script
# unpacks the official image and runs its vLLM/proxy processes on the host.
set -euo pipefail

WALLET=${WALLET:?Set WALLET to a tc1... payout address}
LABEL=${LABEL:-vast-hostrun}
WORKER_COUNT=${WORKER_COUNT:-0}
ROOT=/opt/tensorcash-boblabs/root
IMAGE_DIR=/opt/tensorcash-boblabs/image
IMAGE=/opt/tensorcash-boblabs/miner-image.tar.gz
MODEL=/models/qwen3-8b
REV=9c925d64d72725edaf899c6cb9c377fd0709d9c5
POOL=https://tensorcash.boblabs.eu

case "$WALLET" in tc1q*) : ;; *) echo "[B] WALLET must be a tc1... address"; exit 2;; esac
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends aria2 build-essential ca-certificates curl python3 python3.10-dev

mapfile -t GPUS < <(nvidia-smi --query-gpu=index,memory.total --format=csv,noheader,nounits |
  awk -F, '$2+0 >= 23000 {gsub(/ /, "", $1); print $1}')
[ "${#GPUS[@]}" -gt 0 ] || { echo "[B] No NVIDIA GPU with 23 GB VRAM found"; exit 1; }
if [ "$WORKER_COUNT" -gt 0 ] && [ "$WORKER_COUNT" -lt "${#GPUS[@]}" ]; then GPUS=("${GPUS[@]:0:WORKER_COUNT}"); fi
echo "[B] GPUs: ${GPUS[*]}"

mkdir -p "$(dirname "$IMAGE")" "$MODEL" /data/boblabs-cache /data/boblabs-triton
if [ ! -f "$ROOT/usr/local/bin/vllm" ]; then
  echo "[B] Fetching official image SHA-256"
  expected=$(curl --fail --silent --show-error --location --retry 12 --retry-all-errors --retry-delay 5 \
    "$POOL/dl/miner-image.tar.gz.sha256" | awk 'NR==1 {print $1}')
  [ -n "$expected" ] || { echo "[B] Could not fetch official image SHA-256"; exit 1; }
  for attempt in 1 2 3; do
    aria2c --continue=true --file-allocation=none --max-connection-per-server=8 --split=8 --min-split-size=16M \
      --retry-wait=5 --max-tries=0 -d "$(dirname "$IMAGE")" -o "$(basename "$IMAGE")" \
      "$POOL/dl/miner-image.tar.gz"
    actual=$(sha256sum "$IMAGE" | awk '{print $1}')
    if [ "$actual" = "$expected" ]; then
      break
    fi
    echo "[B] Image SHA-256 mismatch on attempt $attempt; redownloading"
    rm -f "$IMAGE" "$IMAGE.aria2"
    [ "$attempt" -lt 3 ] || { echo "[B] Image SHA-256 mismatch after retries"; exit 1; }
  done
  rm -rf "$IMAGE_DIR" "$ROOT"; mkdir -p "$IMAGE_DIR" "$ROOT"
  tar -xzf "$IMAGE" -C "$IMAGE_DIR"
  python3 - "$IMAGE_DIR" "$ROOT" <<'PY'
import json, os, shutil, subprocess, sys
image, root = sys.argv[1:]
layers = json.load(open(os.path.join(image, "manifest.json")))[0]["Layers"]
for layer in layers:
    path = os.path.join(image, layer)
    for name in subprocess.check_output(["tar", "-tf", path], text=True).splitlines():
        name = name.removeprefix("./")
        base, parent = os.path.basename(name), os.path.dirname(name)
        if base == ".wh..wh..opq":
            target = os.path.join(root, parent)
            if os.path.isdir(target):
                for child in os.listdir(target): shutil.rmtree(os.path.join(target, child), ignore_errors=True) if os.path.isdir(os.path.join(target, child)) else os.unlink(os.path.join(target, child))
        elif base.startswith(".wh."):
            target = os.path.join(root, parent, base[4:])
            if os.path.isdir(target) and not os.path.islink(target): shutil.rmtree(target, ignore_errors=True)
            elif os.path.lexists(target): os.unlink(target)
    subprocess.run(["tar", "--exclude=.wh.*", "--exclude=*/.wh.*", "-xpf", path, "-C", root], check=True)
PY
  # The verified archive and Docker layers are only bootstrap material. The
  # extracted runtime is sufficient for later starts, so reclaim the disk.
  rm -rf "$IMAGE_DIR" "$IMAGE"
fi

# vLLM compiles a small native extension on the host. The extracted runtime
# needs the host's matching Python configuration header for that build.
if [ -f /usr/include/x86_64-linux-gnu/python3.10/pyconfig.h ]; then
  mkdir -p "$ROOT/usr/include/x86_64-linux-gnu/python3.10"
  cp -f /usr/include/x86_64-linux-gnu/python3.10/pyconfig.h "$ROOT/usr/include/x86_64-linux-gnu/python3.10/"
fi

make_node() {
  local name=$1 src=/dev/$1 dst=$ROOT/dev/$1 major minor
  [ -e "$src" ] || return 0
  read -r major minor < <(stat -c '%t %T' "$src")
  [ -e "$dst" ] || mknod -m 666 "$dst" c "$((16#$major))" "$((16#$minor))"
}
mkdir -p "$ROOT/dev"
for dev in null zero random urandom tty nvidiactl nvidia-uvm nvidia-uvm-tools; do make_node "$dev"; done
for gpu in "${GPUS[@]}"; do make_node "nvidia$gpu"; done

files=(config.json generation_config.json merges.txt model.safetensors.index.json tokenizer.json tokenizer_config.json vocab.json model-00001-of-00005.safetensors model-00002-of-00005.safetensors model-00003-of-00005.safetensors model-00004-of-00005.safetensors model-00005-of-00005.safetensors)
if [ ! -s "$MODEL/model-00005-of-00005.safetensors" ]; then
  : >/tmp/qwen-urls.txt
  for file in "${files[@]}"; do printf '%s/Qwen/Qwen3-8B/resolve/%s/%s\n  out=%s\n  dir=%s\n' https://huggingface.co "$REV" "$file" "$file" "$MODEL" >>/tmp/qwen-urls.txt; done
  aria2c --continue=true --file-allocation=none --max-concurrent-downloads=5 --max-connection-per-server=4 --split=4 --min-split-size=16M --retry-wait=5 --max-tries=0 -i /tmp/qwen-urls.txt
fi

curl -fsSL "$POOL/install.sh" -o /opt/tensorcash-boblabs/install.sh
chmod 600 /opt/tensorcash-boblabs/install.sh
JOIN_TOKEN=$(sed -n 's/^JOIN_TOKEN="\([^"]*\)".*/\1/p' /opt/tensorcash-boblabs/install.sh)
[ -n "$JOIN_TOKEN" ] || { echo "[B] Could not obtain current broker credentials"; exit 1; }

base_env() {
  export PYTHONHOME="$ROOT/usr"
  export PYTHONPATH="$ROOT/app:$ROOT/app/miner-proxy/src:$ROOT/usr/local/lib/python3.10/dist-packages:$ROOT/usr/lib/python3.10"
  export LD_LIBRARY_PATH="$ROOT/usr/local/lib/python3.10/dist-packages/torch/lib:$(find "$ROOT/usr/local/lib/python3.10/dist-packages/nvidia" -type d -path '*/lib' -printf '%p:' 2>/dev/null)$ROOT/usr/lib/x86_64-linux-gnu:$ROOT/lib/x86_64-linux-gnu"
  export PATH="$ROOT/usr/local/bin:$ROOT/usr/bin:/usr/bin:/bin"
  export HOME="$ROOT/home/worker" HF_HOME=/models/hub XDG_CACHE_HOME=/data/boblabs-cache TRITON_CACHE_DIR=/data/boblabs-triton
}

for slot in "${!GPUS[@]}"; do
  gpu=${GPUS[$slot]}; vport=$((8000 + slot)); pport=$((8080 + slot)); zport=$((7002 + slot)); name="${LABEL}-gpu${gpu}"
  cat >"/opt/tensorcash-boblabs/run-vllm-$slot.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
ROOT='$ROOT'
$(declare -f base_env)
base_env
export CUDA_VISIBLE_DEVICES=$gpu VLLM_ENABLE_POW=1 POW_EGRESS_MODE=broker POW_PROXY_ENABLE=false ZMQ_PUSH_HOST=127.0.0.1 ZMQ_PUSH_PORT=$zport POW_PROCESSOR_MODE=cpp VLLM_ENABLE_RESPONSES_API_STORE=1
while true; do
  if "$ROOT/usr/local/bin/vllm" serve "$MODEL" --served-model-name Qwen/Qwen3-8B --trust-remote-code --tensor-parallel-size 1 --max-num-seqs 32 --host 127.0.0.1 --port $vport --api-key internal-secret --download-dir /models/hub --load-format safetensors --max-model-len 2048 --enable-prompt-tokens-details --gpu-memory-utilization 0.85 --enforce-eager; then
    status=0
  else
    status=\$?
  fi
  echo "[B] vLLM exited for GPU $gpu with status \$status; restarting in 15 seconds" >&2
  sleep 15
done
EOF
  cat >"/opt/tensorcash-boblabs/run-proxy-$slot.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
ROOT='$ROOT'
$(declare -f base_env)
base_env
export CUDA_VISIBLE_DEVICES=$gpu WORKER_MODE=broker STANDALONE_MODE=false API_KEY=internal-secret BROKER_WS_URL=wss://tensorcash.boblabs.eu/v1/ws PROVIDER_JWT_TOKEN='$JOIN_TOKEN' WORKER_ID='${WALLET}.${name}' MINING_ENABLED=true MINING_NETWORKS=tensor POW_V3_ADMISSION_MODE=off MODEL_DIFFICULTY_NORMALIZER=1000000 TARGET_URL=http://127.0.0.1:$vport HTTP_HOST=127.0.0.1 HTTP_PORT=$pport MAX_MODEL_LEN=2048 MAX_NUM_SEQS=32 MIN_ACTIVE_REQUESTS=32 DUMMY_MAX_TOKENS=256 MONITOR_INTERVAL=0.5 WORKER_CAPACITY=8 COMPUTE_TYPE=nvidia-8.6 GPU_MODEL=RTX-3090 GPU_MEMORY_GB=24 PROOF_COLLECTOR_PORT=$zport PROOF_CACHE_ENABLED=true
cd "$ROOT/app/miner-proxy/src"
while true; do
  if "$ROOT/usr/bin/python3.10" main.py; then
    status=0
  else
    status=\$?
  fi
  echo "[B] proxy exited for GPU $gpu with status \$status; restarting in 15 seconds" >&2
  sleep 15
done
EOF
  chmod 700 "/opt/tensorcash-boblabs/run-vllm-$slot.sh" "/opt/tensorcash-boblabs/run-proxy-$slot.sh"
  nohup setsid "/opt/tensorcash-boblabs/run-vllm-$slot.sh" >"/opt/tensorcash-boblabs/vllm-$slot.log" 2>&1 </dev/null &
  for _ in $(seq 1 90); do curl -fsS "http://127.0.0.1:$vport/health" >/dev/null && break; sleep 5; done
  curl -fsS "http://127.0.0.1:$vport/health" >/dev/null || { echo "[B] vLLM worker $slot did not become healthy"; continue; }
  nohup setsid "/opt/tensorcash-boblabs/run-proxy-$slot.sh" >"/opt/tensorcash-boblabs/proxy-$slot.log" 2>&1 </dev/null &
  echo "[B] started $name on GPU $gpu"
done

echo "[B] Workers started. Watch: grep -R 'Sent MINE_SHARE' /opt/tensorcash-boblabs/proxy-*.log"
# ---- share watchdog: auto-restart any worker stuck at 0 shares --------------
cat > /opt/tensorcash-boblabs/watchdog.py <<'WDPY'
#!/usr/bin/env python3
# Watchdog for the BobLabs 8x3090 TSC rig. Polls the pool /api/wallet; if a
# worker is connected but has 0 shares in the last 10 min for 2 consecutive
# checks, restarts THAT worker's proxy (kills its main.py; the run-proxy-N.sh
# while-loop respawns it). 10-min per-GPU cooldown avoids restart loops during
# the ~2 min warmup after a restart.
import json, os, re, subprocess, sys, time, urllib.request

LOGFILE = "/opt/tensorcash-boblabs/watchdog.log"

def daemonize():
    # double-fork so we reparent to init (PID 1) and escape the sshd session,
    # which otherwise kills setsid children on logout on Vast containers.
    if os.fork() > 0: os._exit(0)
    os.setsid()
    if os.fork() > 0: os._exit(0)
    sys.stdout.flush(); sys.stderr.flush()
    fd = os.open(LOGFILE, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)
    os.dup2(fd, 1); os.dup2(fd, 2)
    devnull = os.open(os.devnull, os.O_RDONLY); os.dup2(devnull, 0)

if os.environ.get("WD_DAEMON") == "1":
    daemonize()

WALLET   = os.environ.get("WALLET", "tc1qlpf7dccznemszqvg4psqgmx5lmllr699w8wjuk")
API      = "https://tensorcash.boblabs.eu/api/wallet?addr=" + WALLET
INTERVAL = 180     # seconds between checks
ZEROS    = 2       # consecutive zero-checks before acting
COOLDOWN = 600     # min seconds between restarts of the same GPU

zeros, last_restart = {}, {}

def log(msg):
    print(time.strftime("%Y-%m-%d %H:%M:%S") + " " + msg, flush=True)

def gpu_of(label):
    m = re.search(r"gpu(\d+)$", label or "")
    return m.group(1) if m else None

def restart_gpu(g):
    try:
        pids = subprocess.check_output(["pgrep", "-f", "main.py"], text=True).split()
    except subprocess.CalledProcessError:
        return None
    tag1 = ("gpu%s" % g).encode()
    tag2 = ("CUDA_VISIBLE_DEVICES=%s" % g).encode()
    for pid in pids:
        try:
            env = open("/proc/%s/environ" % pid, "rb").read()
        except OSError:
            continue
        # match this GPU's worker precisely (WORKER_ID ...gpuN + CUDA_VISIBLE_DEVICES=N)
        if tag1 in env and (tag2 in env or b"CUDA_VISIBLE_DEVICES=%b" % g.encode() in env):
            subprocess.run(["kill", "-9", pid])
            return pid
    return None

log("watchdog started; polling %s every %ss" % (API, INTERVAL))
while True:
    try:
        with urllib.request.urlopen(API, timeout=25) as r:
            d = json.load(r)
        machines = d.get("machines", [])
        summary = " ".join("g%s=%s" % (gpu_of(m["label"]), m.get("shares_10m", 0)) for m in machines)
        for m in machines:
            g = gpu_of(m.get("label"))
            if g is None:
                continue
            conn = m.get("connected", False)
            s = m.get("shares_10m", 0) or 0
            if conn and s == 0:
                zeros[g] = zeros.get(g, 0) + 1
                if zeros[g] >= ZEROS and (time.time() - last_restart.get(g, 0)) > COOLDOWN:
                    pid = restart_gpu(g)
                    log("RESTART gpu%s (0 shares x%d) killed pid=%s | %s" % (g, zeros[g], pid, summary))
                    last_restart[g] = time.time()
                    zeros[g] = 0
            else:
                zeros[g] = 0
    except Exception as e:
        log("poll error: %r" % e)
    time.sleep(INTERVAL)
WDPY
WALLET="$WALLET" nohup setsid python3 -u /opt/tensorcash-boblabs/watchdog.py >/opt/tensorcash-boblabs/watchdog.log 2>&1 </dev/null &
echo "[B] share watchdog started (auto-restarts workers stuck at 0 shares)"

tail -F /opt/tensorcash-boblabs/proxy-*.log
