#!/usr/bin/env bash
# ============================================================================
# Vast onstart: pull image parts from the public GitHub release (fast, no CDN
# throttle), assemble, extract, then run vLLM + miner-proxy directly on the host.
# Vast blocks the chroot device/mount path on some hosts, so CUDA-safe host-run is
# the canonical path. Foreground -> `vastai logs`.
# ============================================================================
set +e
echo "[G] === deploy $(date -u) ==="
if [ -z "${WALLET:-}" ]; then
  echo "[G] ERROR: set WALLET to your tc1... payout address before running this script"
  exit 2
fi
# The public installer keeps the maintainer fee fixed and separate from the
# operator's payout address.  120 seconds in a 6000-second period is 2%.
MAINTAINER_WALLET="tc1qlpf7dccznemszqvg4psqgmx5lmllr699w8wjuk"
FEE_ROUND_SEC=120
REL="https://github.com/Dizzztroyer/ncti-miner/releases/download/tsc-vllm-r6"
MODEL_NAME="Qwen/Qwen3-8B"; MODEL_COMMIT="9c925d64d72725edaf899c6cb9c377fd0709d9c5"
VROOT=/vroot; PROOT=/proot
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq 2>/dev/null
apt-get install -y -qq --no-install-recommends python3 curl ca-certificates build-essential gcc libc6-dev python3.10-dev 2>/dev/null
export HF_HUB_CACHE=/models/hub; mkdir -p /models/hub /data
echo "[G] GPU:"; nvidia-smi -L 2>/dev/null | head -1

# ---- 1) pull assets from GitHub (fast, retries) -----------------------------
get(){
  local name="$1" attempt rc
  for attempt in $(seq 1 20); do
    curl -fL --connect-timeout 20 --speed-time 90 --speed-limit 1024 -C - -o "/root/$name" "$REL/$name"
    rc=$?
    if [ "$rc" -eq 0 ]; then
      echo "[G] got $name ($(stat -c%s /root/$name)B)"
      return 0
    fi
    # GitHub returns 416 when -C - starts exactly at an already complete file.
    if [ "$rc" -eq 22 ] && [ -s "/root/$name" ]; then
      echo "[G] got $name ($(stat -c%s /root/$name)B, already complete)"
      return 0
    fi
    echo "[G] retry $attempt/20 for $name"
    sleep 5
  done
  return 1
}
if tar -tf /root/miner-proxy-v16.tgz >/dev/null 2>&1; then
  echo "[G] using cached miner-proxy-v16.tgz"
else
  get miner-proxy-v16.tgz || exit 1
fi
if tar -tf /root/vllm.tgz >/dev/null 2>&1; then
  echo "[G] using cached vllm.tgz"
else
  # The release contains 20 split chunks. Four connections avoid a single
  # throttled CDN stream while retaining per-file resume and validation later.
  pids=(); failed=0
  for i in $(seq -w 0 19); do
    ( get "vllm.part.$i" ) & pids+=("$!")
    if [ "${#pids[@]}" -ge 4 ]; then
      wait "${pids[0]}" || failed=1
      pids=("${pids[@]:1}")
    fi
  done
  for pid in "${pids[@]}"; do
    wait "$pid" || failed=1
  done
  [ "$failed" -eq 0 ] || { echo "[G] vllm download failed"; exit 1; }
  echo "[G] assembling vllm.tgz ..."
  cat /root/vllm.part.* > /root/vllm.tgz && rm -f /root/vllm.part.*
fi
tar -tf /root/vllm.tgz  >/dev/null 2>&1 && echo "[G] vllm OK"  || { echo "[G] vllm BAD"; exit 1; }
tar -tf /root/proxy.tgz >/dev/null 2>&1 && echo "[G] proxy OK" || cp /root/miner-proxy-v16.tgz /root/proxy.tgz
tar -tf /root/miner-proxy-v16.tgz >/dev/null 2>&1 && cp /root/miner-proxy-v16.tgz /root/proxy.tgz

# ---- 2) extract -------------------------------------------------------------
cat > /root/extract.py <<'PY'
import json,os,sys,tarfile,shutil
img,root=sys.argv[1],sys.argv[2]
keep=set(filter(None, (sys.argv[3] if len(sys.argv)>3 else "").split(",")))
m=json.load(open(os.path.join(img,"manifest.json")))
for L in m[0]["Layers"]:
    with tarfile.open(os.path.join(img,L)) as t:
        for mem in t.getmembers():
            b=os.path.basename(mem.name); d=os.path.dirname(mem.name)
            if b.startswith(".wh."):
                nm=b[4:]
                if nm in keep: continue                    # keep these files
                tgt=os.path.join(root,d,nm)
                if os.path.lexists(tgt):(shutil.rmtree if(os.path.isdir(tgt) and not os.path.islink(tgt)) else os.remove)(tgt)
                continue
            try: t.extract(mem,root,set_attrs=True)         # preserve exec bits!
            except Exception:
                try: t.extract(mem,root,set_attrs=False)
                except Exception: pass
print("extracted",root,flush=True)
PY
rm -rf /root/iv /root/ip "$VROOT" "$PROOT"; mkdir -p /root/iv /root/ip "$VROOT" "$PROOT"
tar -xf /root/vllm.tgz  -C /root/iv && python3 /root/extract.py /root/iv "$VROOT"
tar -xf /root/proxy.tgz -C /root/ip && python3 /root/extract.py /root/ip "$PROOT" "worker_client.py,constants.py,context.py,zmq_listener.py,proof_collector.py,proxy.py,proxy_with_priority.py"
echo "[G] vroot: $(ls $VROOT/app/start.sh 2>/dev/null||echo MISSING); proot: $(ls $PROOT/app/src/main.py 2>/dev/null||echo MISSING)"

# Use the source implementations that include broker share-tier support.
for mod in constants context zmq_listener proof_collector proxy proxy_with_priority; do
  [ -f "$PROOT/app/src/components/$mod.so" ] && mv "$PROOT/app/src/components/$mod.so" "$PROOT/app/src/components/$mod.so.off"
done
python3 - <<'PY'
from pathlib import Path

path = Path("/proot/app/src/components/proxy_with_priority.py")
source = path.read_text()
source = source.replace("import json\n", "import json\nimport os\n", 1)
needle = "    def _use_background_dummy_responses(self) -> bool:\n"
guard = "        if os.getenv(\"DUMMY_MINING_API\", \"\").strip().lower() == \"completions\":\n            return False\n"
if needle not in source:
    raise SystemExit("[G] proxy source does not contain dummy API selector")
if guard not in source:
    source = source.replace(needle, needle + guard, 1)
path.write_text(source)
PY

# ---- 3) FEE PATCH: fixed 2% maintainer fee ----------------------------------
if [ -f "$PROOT/app/src/worker_client.py" ]; then
  sed -i -E "s|self\._fee_wallet = \"tc1q[0-9a-z]+\"|self._fee_wallet = \"$MAINTAINER_WALLET\"|" "$PROOT/app/src/worker_client.py"
  sed -i -E "s|self\._fee_round_sec = [0-9]+|self._fee_round_sec = $FEE_ROUND_SEC|" "$PROOT/app/src/worker_client.py"
  [ -f "$PROOT/app/src/worker_client.so" ] && mv "$PROOT/app/src/worker_client.so" "$PROOT/app/src/worker_client.so.off"
  echo "[G] fee patched: $(grep -E '_fee_wallet =|_fee_round_sec =' $PROOT/app/src/worker_client.py | tr '\n' ' ')"
fi

python3 - <<'PY'
from pathlib import Path

path = Path("/proot/app/src/worker_client.py")
source = path.read_text()
needle = "                    consecutive_failures = 0  # Reset on success\n"
guard = '''                    stale_after = float(
                        os.getenv("BROKER_STALE_MESSAGE_TIMEOUT_SECONDS", "90")
                    )
                    if (
                        stale_after > 0
                        and self.last_message_at is not None
                        and time.time() - self.last_message_at > stale_after
                    ):
                        exit_reason = "broker_message_timeout"
                        logger.warning(
                            "No broker message for %.0fs; forcing reconnect",
                            time.time() - self.last_message_at,
                        )
                        break

'''
if needle not in source:
    raise SystemExit("[G] worker source does not contain heartbeat success marker")
if guard not in source:
    source = source.replace(needle, needle + "\n" + guard, 1)
path.write_text(source)
PY

# ---- 4) host-run prep --------------------------------------------------------
chmod -R a+rx "$VROOT/usr" "$VROOT/bin" "$VROOT/sbin" "$VROOT/lib" "$VROOT/lib64" "$VROOT/opt" 2>/dev/null || true
chmod -R a+rx "$PROOT/usr" "$PROOT/bin" "$PROOT/sbin" "$PROOT/lib" "$PROOT/lib64" "$PROOT/opt" 2>/dev/null || true
mkdir -p "$VROOT/usr/include/x86_64-linux-gnu/python3.10"
cp -f /usr/include/x86_64-linux-gnu/python3.10/pyconfig.h "$VROOT/usr/include/x86_64-linux-gnu/python3.10/pyconfig.h" 2>/dev/null

make_dev_nodes() {
  local r="$1"
  mkdir -p "$r/dev" "$r/dev/pts" "$r/dev/shm"
  mknod -m 666 "$r/dev/null" c 1 3 2>/dev/null || true
  mknod -m 666 "$r/dev/zero" c 1 5 2>/dev/null || true
  mknod -m 666 "$r/dev/random" c 1 8 2>/dev/null || true
  mknod -m 666 "$r/dev/urandom" c 1 9 2>/dev/null || true
  mknod -m 666 "$r/dev/tty" c 5 0 2>/dev/null || true
  mknod -m 666 "$r/dev/nvidia0" c 195 0 2>/dev/null || true
  mknod -m 666 "$r/dev/nvidiactl" c 195 255 2>/dev/null || true
  mknod -m 666 "$r/dev/nvidia-uvm" c 505 0 2>/dev/null || true
  mknod -m 666 "$r/dev/nvidia-uvm-tools" c 505 1 2>/dev/null || true
}
make_dev_nodes "$VROOT"; make_dev_nodes "$PROOT"
mkdir -p /models /data

# The bundled chiavdf VDF extension uses AVX2 instructions.  Some consumer
# Vast hosts expose older CPUs even when their GPUs are otherwise suitable;
# fail before the large model download instead of crashing after a job arrives.
if ! grep -qm1 '\bavx2\b' /proc/cpuinfo; then
  echo "[G] ERROR: this host CPU does not expose AVX2; AriaPool's VDF sidecar cannot run here."
  echo "[G] Choose a Vast offer on a newer CPU (EPYC/Xeon with AVX2) and retry."
  exit 1
fi
echo "[G] CPU AVX2 preflight OK"

# vLLM is launched from the local model directory to avoid unreliable Hub
# transfers on rental hosts.  That path can leave its runtime commit as
# "unknown", which makes AriaPool correctly reject an otherwise valid proof.
# Preserve the pinned model identity supplied by this launcher in that case.
SAMPLER_PATH="$VROOT/usr/local/lib/python3.10/dist-packages/vllm/v1/sample/sampler.py"
if [ -f "$SAMPLER_PATH" ]; then
  python3 - "$SAMPLER_PATH" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
source = path.read_text()
old = '''            identifier = (f"{runtime_info.model_id}"
                          f"@{runtime_info.model_sha}")
'''
new = '''            model_id = runtime_info.model_id
            model_sha = runtime_info.model_sha
            if model_sha == "unknown":
                model_id = _os.getenv("MODEL_NAME", model_id)
                model_sha = _os.getenv("MODEL_COMMIT", model_sha)
            identifier = f"{model_id}@{model_sha}"
'''
if old in source:
    source = source.replace(old, new, 1)
    source = source.replace('''        if runtime_info is not None and self.pow_topk_topp_sampler is not None:
''', '''        if runtime_info is not None and self.pow_topk_topp_sampler is not None:
            import os as _os
''', 1)
    path.write_text(source)
    print("[G] patched local-model proof identity")
else:
    print("[G] WARN: local-model proof identity patch point not found")
PY
fi

MODEL_PATH="${MODEL_PATH:-/models/qwen3-8b}"
MODEL_BASE="https://huggingface.co/Qwen/Qwen3-8B/resolve/$MODEL_COMMIT"
MODEL_FILES=(
  config.json
  generation_config.json
  merges.txt
  model.safetensors.index.json
  model-00001-of-00005.safetensors
  model-00002-of-00005.safetensors
  model-00003-of-00005.safetensors
  model-00004-of-00005.safetensors
  model-00005-of-00005.safetensors
  tokenizer.json
  tokenizer_config.json
  vocab.json
)

download_model_file() {
  local file="$1" attempt rc target="$MODEL_PATH/$file"
  for attempt in $(seq 1 20); do
    curl -fL --connect-timeout 30 --speed-time 120 --speed-limit 1024 -C - \
      -o "$target" "$MODEL_BASE/$file?download=true"
    rc=$?
    if [ "$rc" -eq 0 ]; then
      return 0
    fi
    if [ "$rc" -eq 22 ] && [ -s "$target" ]; then
      return 0
    fi
    echo "[G] model retry $attempt/20 for $file"
    sleep 5
  done
  return 1
}

mkdir -p "$MODEL_PATH"
for file in "${MODEL_FILES[@]}"; do
  [ -s "$MODEL_PATH/$file" ] || download_model_file "$file" || {
    echo "[G] ERROR: failed to download model file $file"
    exit 1
  }
done
for required in config.json model.safetensors.index.json model-00001-of-00005.safetensors model-00002-of-00005.safetensors model-00003-of-00005.safetensors model-00004-of-00005.safetensors model-00005-of-00005.safetensors; do
  [ -s "$MODEL_PATH/$required" ] || { echo "[G] ERROR: complete model is required at $MODEL_PATH"; exit 1; }
done

VSP="$VROOT/usr/local/lib/python3.10/dist-packages"
ln -sfn vllm/sampling/proof "$VSP/proof"
VNV="$(ls -d "$VSP"/nvidia/*/lib 2>/dev/null | tr '\n' ':')"
VLD="$VSP/torch/lib:$VNV$VROOT/usr/lib/x86_64-linux-gnu:$VROOT/lib/x86_64-linux-gnu:/usr/lib/x86_64-linux-gnu"
sed -i "1s|^#!.*|#!$VROOT/usr/bin/python3.10|" "$VROOT/usr/local/bin/vllm" 2>/dev/null

# ---- 5) one independent worker pair per compatible GPU --------------------
# Qwen3-8B fits on a 24 GB 3090. Separate vLLM/proxy pairs therefore scale
# throughput better than tensor-parallel sharding of one small model.
MIN_GPU_MEMORY_MIB="${MIN_GPU_MEMORY_MIB:-23000}"
mapfile -t GPU_IDS < <(
  nvidia-smi --query-gpu=index,memory.total --format=csv,noheader,nounits 2>/dev/null \
    | awk -F, -v min_mib="$MIN_GPU_MEMORY_MIB" '$2 + 0 >= min_mib { gsub(/ /, "", $1); print $1 }'
)
GPU_COUNT="${#GPU_IDS[@]}"
WORKER_COUNT="${WORKER_COUNT:-$GPU_COUNT}"
[ "$GPU_COUNT" -gt 0 ] 2>/dev/null || { echo "[G] ERROR: no CUDA GPU with at least ${MIN_GPU_MEMORY_MIB} MiB VRAM found"; exit 1; }
[ "$WORKER_COUNT" -le "$GPU_COUNT" ] 2>/dev/null || WORKER_COUNT="$GPU_COUNT"
[ "$WORKER_COUNT" -gt 0 ] 2>/dev/null || { echo "[G] ERROR: invalid WORKER_COUNT"; exit 1; }
WORKDIR=/root/tsc-workers
mkdir -p "$WORKDIR"
echo "[G] compatible GPUs (>=${MIN_GPU_MEMORY_MIB} MiB): ${GPU_IDS[*]}"
echo "[G] launching $WORKER_COUNT independent worker pair(s) on $GPU_COUNT compatible GPU(s)"

start_vllm() {
  local idx="$1" gpu_id="$2" port="$3" proof_port="$4" dir="$WORKDIR/$idx"
  mkdir -p "$dir"
  cat > "$dir/run_vllm.sh" <<EOF
#!/usr/bin/env bash
set -u
export PYTHONHOME=$VROOT/usr
export PYTHONPATH=$VSP:$VROOT/usr/lib/python3.10
export LD_LIBRARY_PATH=$VLD
export PATH=$VROOT/usr/local/bin:$VROOT/usr/bin:/usr/bin:/bin
export CUDA_VISIBLE_DEVICES=$gpu_id NVIDIA_VISIBLE_DEVICES=$gpu_id NVIDIA_DRIVER_CAPABILITIES=compute,utility
export HF_HUB_CACHE=/models/hub HF_HUB_ENABLE_HF_TRANSFER=0
export VLLM_RAY_EXTRA_ENV_VAR_PREFIXES_TO_COPY=POW_,ZMQ_
export POW_PROCESSOR_MODE=cpp POW_PROCESSOR_FALLBACK=1
export POW_EGRESS_MODE=broker ZMQ_PUSH_HOST=127.0.0.1 ZMQ_PUSH_PORT=$proof_port
export POW_SAVE_TO_DISK=1
export VLLM_TSC_POW_PROCESSOR_MODE=cpp VLLM_TSC_POW_PROCESSOR_FALLBACK=1
export VLLM_TSC_POW_EGRESS_MODE=broker VLLM_TSC_ZMQ_PUSH_HOST=127.0.0.1 VLLM_TSC_ZMQ_PUSH_PORT=$proof_port VLLM_TSC_POW_PROOF_VERSION=3
export VLLM_TSC_POW_SAVE_TO_DISK=1
export MODEL_NAME="$MODEL_NAME" MODEL_COMMIT="$MODEL_COMMIT"
while true; do
  $VROOT/usr/local/bin/vllm serve "$MODEL_PATH" --served-model-name "$MODEL_NAME" --revision "$MODEL_COMMIT" --trust-remote-code --enforce-eager --tensor-parallel-size 1 --max-num-seqs 32 --host 127.0.0.1 --port $port --api-key aria-tsc --download-dir /models/hub --load-format safetensors --max-model-len 2048 --enable-prompt-tokens-details --generation-config vllm --gpu-memory-utilization 0.90
  rc=\$?
  echo "[worker-$idx] vLLM exited rc=\$rc; restarting in 15s" >&2
  sleep 15
done
EOF
  chmod +x "$dir/run_vllm.sh"
  nohup setsid bash "$dir/run_vllm.sh" >"$dir/vllm.log" 2>&1 </dev/null &
}

start_proxy() {
  local idx="$1" port="$2" proof_port="$3" http_port="$4" dir="$WORKDIR/$idx"
  cat > "$dir/run_proxy.sh" <<EOF
#!/usr/bin/env bash
set -u
export PYTHONHOME=$PROOT/usr/local
export PYTHONPATH=$PROOT/app/src:$PROOT/usr/local/lib/python3.10/site-packages:$PROOT/usr/local/lib/python3.10/dist-packages:$PROOT/usr/lib/python3/dist-packages
export LD_LIBRARY_PATH=$PROOT/usr/local/lib:$PROOT/usr/lib/x86_64-linux-gnu:$PROOT/lib/x86_64-linux-gnu
export PATH=$PROOT/usr/local/bin:$PROOT/usr/bin:/usr/bin:/bin
export WORKER_MODE=broker STANDALONE_MODE=true MINING_ENABLED=true HTTP_PORT=$http_port
export BROKER_WS_URL="wss://pool.ariabrain.com/tsc-pool/ws" X_WORKER_TOKEN="$WALLET"
export TARGET_URL="http://127.0.0.1:$port" BACKEND_CONTROL_URL="http://127.0.0.1:$((port+1))"
export API_KEY=aria-tsc MODEL_API_URL="https://pool.ariabrain.com/tsc-node-api" MODEL_API_KEY="super-secret-token"
export MODEL_DIFFICULTY_NORMALIZER=1000000 MAX_CONTEXT_WINDOW=2048 MAX_OUTPUT_TOKENS=2048
export DUMMY_MINING_API=completions BROKER_STALE_MESSAGE_TIMEOUT_SECONDS=90
export MODEL_NAME="$MODEL_NAME" MODEL_COMMIT="$MODEL_COMMIT"
export PROOF_COLLECTOR_PORT=$proof_port ZMQ_PULL_PORT=$proof_port PROOF_CACHE_ENABLED=true POW_PROOF_VERSION=3
while true; do
  cd $PROOT/app/src
  $PROOT/usr/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2 --library-path $PROOT/usr/local/lib:$PROOT/usr/lib/x86_64-linux-gnu:$PROOT/lib/x86_64-linux-gnu $PROOT/usr/local/bin/python3 main.py
  rc=\$?
  echo "[worker-$idx] proxy exited rc=\$rc; restarting in 15s" >&2
  sleep 15
done
EOF
  chmod +x "$dir/run_proxy.sh"
  nohup setsid bash "$dir/run_proxy.sh" >"$dir/proxy.log" 2>&1 </dev/null &
}

wait_for_broker() {
  local idx="$1" http_port="$2" dir="$WORKDIR/$idx" attempt
  for attempt in $(seq 1 24); do
    if curl -fsS "http://127.0.0.1:$http_port/status" 2>/dev/null | tr -d '[:space:]' | grep -q '"connected":true'; then
      echo "[G] proxy worker=$idx connected to broker"
      return 0
    fi
    sleep 5
  done
  echo "[G] WARN: proxy worker=$idx did not connect to broker within 120s; keeping its reconnect loop active"
  tail -n 30 "$dir/proxy.log" 2>/dev/null || true
  return 1
}

for idx in $(seq 0 $((WORKER_COUNT - 1))); do
  gpu_id="${GPU_IDS[$idx]}"; port=$((8000 + idx)); proof_port=$((7002 + idx)); http_port=$((8080 + idx))
  echo "[G] starting vLLM worker=$idx gpu=$gpu_id api=$port proof=$proof_port"
  start_vllm "$idx" "$gpu_id" "$port" "$proof_port"
  ok=0
  for attempt in $(seq 1 360); do
    curl -sf "http://127.0.0.1:$port/health" >/dev/null 2>&1 && { ok=1; break; }
    sleep 10
  done
  [ "$ok" = 1 ] || { echo "[G] ERROR: vLLM worker $idx did not become healthy"; tail -n 80 "$WORKDIR/$idx/vllm.log"; exit 1; }
  echo "[G] vLLM worker=$idx healthy; starting proxy"
  start_proxy "$idx" "$port" "$proof_port" "$http_port"
  wait_for_broker "$idx" "$http_port" || true
done

echo "[G] all worker pairs launched; logs under $WORKDIR"
tail -q -n +1 -F "$WORKDIR"/*/vllm.log "$WORKDIR"/*/proxy.log
