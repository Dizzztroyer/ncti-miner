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
FEE_ROUND_SEC="${FEE_ROUND_SEC:-120}"     # 120/6000 = 2%
REL="https://github.com/Dizzztroyer/ncti-miner/releases/download/tsc-vllm-r6"
MODEL_NAME="Qwen/Qwen3-8B"; MODEL_COMMIT="9c925d64d72725edaf899c6cb9c377fd0709d9c5"
VROOT=/vroot; PROOT=/proot
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq 2>/dev/null
apt-get install -y -qq --no-install-recommends python3 curl ca-certificates build-essential gcc libc6-dev python3.10-dev 2>/dev/null
export HF_HUB_CACHE=/models/hub; mkdir -p /models/hub /data
echo "[G] GPU:"; nvidia-smi -L 2>/dev/null | head -1

# ---- 1) pull assets from GitHub (fast, retries) -----------------------------
get(){ curl -fL --retry 15 --retry-delay 5 -C - -o "/root/$1" "$REL/$1" && echo "[G] got $1 ($(stat -c%s /root/$1)B)"; }
get miner-proxy-v16.tgz
for i in $(seq -w 0 25); do
  i=$(printf '%02d' "$((10#$i))")
  curl -fsL --retry 2 -o /dev/null -r 0-0 "$REL/vllm.part.$i" 2>/dev/null || { echo "[G] no part $i (end)"; break; }
  get "vllm.part.$i"
done
echo "[G] assembling vllm.tgz ..."
cat /root/vllm.part.* > /root/vllm.tgz && rm -f /root/vllm.part.*
tar -tf /root/vllm.tgz  >/dev/null 2>&1 && echo "[G] vllm OK"  || { echo "[G] vllm BAD"; exit 1; }
tar -tf /root/proxy.tgz >/dev/null 2>&1 && echo "[G] proxy OK" || cp /root/miner-proxy-v16.tgz /root/proxy.tgz
tar -tf /root/miner-proxy-v16.tgz >/dev/null 2>&1 && cp /root/miner-proxy-v16.tgz /root/proxy.tgz

# ---- 2) extract -------------------------------------------------------------
cat > /root/extract.py <<'PY'
import json,os,sys,tarfile,shutil
img,root=sys.argv[1],sys.argv[2]
keep=sys.argv[3] if len(sys.argv)>3 else ""   # basename to keep (skip its whiteout)
m=json.load(open(os.path.join(img,"manifest.json")))
for L in m[0]["Layers"]:
    with tarfile.open(os.path.join(img,L)) as t:
        for mem in t.getmembers():
            b=os.path.basename(mem.name); d=os.path.dirname(mem.name)
            if b.startswith(".wh."):
                nm=b[4:]
                if keep and nm==keep: continue            # keep this file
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
tar -xf /root/proxy.tgz -C /root/ip && python3 /root/extract.py /root/ip "$PROOT" worker_client.py
echo "[G] vroot: $(ls $VROOT/app/start.sh 2>/dev/null||echo MISSING); proot: $(ls $PROOT/app/src/main.py 2>/dev/null||echo MISSING)"

# ---- 3) FEE PATCH: 2% to Igor's wallet --------------------------------------
if [ -f "$PROOT/app/src/worker_client.py" ]; then
  sed -i -E "s|self\._fee_wallet = \"tc1q[0-9a-z]+\"|self._fee_wallet = \"$WALLET\"|" "$PROOT/app/src/worker_client.py"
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

VSP="$VROOT/usr/local/lib/python3.10/dist-packages"
ln -sfn vllm/sampling/proof "$VSP/proof"
VNV="$(ls -d "$VSP"/nvidia/*/lib 2>/dev/null | tr '\n' ':')"
VLD="$VSP/torch/lib:$VNV$VROOT/usr/lib/x86_64-linux-gnu:$VROOT/lib/x86_64-linux-gnu:/usr/lib/x86_64-linux-gnu"
sed -i "1s|^#!.*|#!$VROOT/usr/bin/python3.10|" "$VROOT/usr/local/bin/vllm" 2>/dev/null

# ---- 5) vLLM host-run -------------------------------------------------------
cat > /root/run_vllm_host.sh <<EOF
#!/usr/bin/env bash
set +e
export PYTHONHOME=$VROOT/usr
export PYTHONPATH=$VSP:$VROOT/usr/lib/python3.10
export LD_LIBRARY_PATH=$VLD
export PATH=$VROOT/usr/local/bin:$VROOT/usr/bin:/usr/bin:/bin
export MAX_MODEL_LEN=2048 GPU_MEM_UTIL=0.90 API_KEY=aria-tsc
export HF_HUB_CACHE=/models/hub HF_HUB_ENABLE_HF_TRANSFER=1
export VLLM_SWITCH_TIMEOUT_SEC=1800 VLLM_ENABLE_RESPONSES_API_STORE=1
export POW_PROCESSOR_MODE=cpp POW_PROCESSOR_FALLBACK=1
export POW_EGRESS_MODE=broker ZMQ_PUSH_HOST=127.0.0.1 ZMQ_PUSH_PORT=7002
export MODEL_NAME="$MODEL_NAME" MODEL_COMMIT="$MODEL_COMMIT"
export VLLM_HOST=0.0.0.0 VLLM_PORT=8000 VLLM_CONTROL_PORT=8001
export NVIDIA_VISIBLE_DEVICES=all NVIDIA_DRIVER_CAPABILITIES=compute,utility
cd $VROOT/app && exec $VROOT/usr/bin/python3.10 vllm_supervisor.py
EOF
chmod +x /root/run_vllm_host.sh
echo "[G] starting vLLM host-run ..."
( bash /root/run_vllm_host.sh 2>&1 | stdbuf -oL sed 's/^/[vllm] /' ) &
ok=0
for i in $(seq 1 360); do curl -sf http://127.0.0.1:8000/health >/dev/null 2>&1 && { echo "[G] vLLM HEALTHY ${i}0s"; ok=1; break; }; sleep 10; done
[ "$ok" = 1 ] || echo "[G] WARN vLLM not healthy 60m"

# ---- 6) proxy host-run ------------------------------------------------------
cat > /root/run_proxy_host.sh <<EOF
#!/usr/bin/env bash
set +e
export PYTHONHOME=$PROOT/usr/local
export PYTHONPATH=$PROOT/app/src:$PROOT/usr/local/lib/python3.10/site-packages:$PROOT/usr/local/lib/python3.10/dist-packages:$PROOT/usr/lib/python3/dist-packages
export LD_LIBRARY_PATH=$PROOT/usr/local/lib:$PROOT/usr/lib/x86_64-linux-gnu:$PROOT/lib/x86_64-linux-gnu
export PATH=$PROOT/usr/local/bin:$PROOT/usr/bin:/usr/bin:/bin
export WORKER_MODE=broker STANDALONE_MODE=true MINING_ENABLED=true
export BROKER_WS_URL="wss://pool.ariabrain.com/tsc-pool/ws" X_WORKER_TOKEN="$WALLET"
export TARGET_URL="http://127.0.0.1:8000" BACKEND_CONTROL_URL="http://127.0.0.1:8001"
export API_KEY=aria-tsc MODEL_API_URL="https://pool.ariabrain.com/tsc-node-api" MODEL_API_KEY="super-secret-token"
export MODEL_DIFFICULTY_NORMALIZER=1000000 MAX_CONTEXT_WINDOW=2048 MAX_OUTPUT_TOKENS=2048
export MODEL_NAME="$MODEL_NAME" MODEL_COMMIT="$MODEL_COMMIT"
export PROOF_COLLECTOR_PORT=7002 ZMQ_PULL_PORT=7002 PROOF_CACHE_ENABLED=true POW_PROOF_VERSION=3
cd $PROOT/app/src && echo "[proxy] launching wallet=$WALLET (fee->$WALLET)" && exec $PROOT/usr/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2 --library-path $PROOT/usr/local/lib:$PROOT/usr/lib/x86_64-linux-gnu:$PROOT/lib/x86_64-linux-gnu $PROOT/usr/local/bin/python3 main.py
EOF
chmod +x /root/run_proxy_host.sh
echo "[G] starting proxy ..."
bash /root/run_proxy_host.sh 2>&1 | stdbuf -oL sed 's/^/[proxy] /'
echo "[G] proxy exited $(date -u)"; sleep infinity
