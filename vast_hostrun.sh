#!/usr/bin/env bash
# ============================================================================
# HOST-RUN deploy (no chroot). Vast blocks mounting /proc,/sys,/dev into a
# chroot, so CUDA fails there. Instead we run the image's python + vLLM/proxy
# DIRECTLY on the host (which has working CUDA), pointing PYTHONHOME/PYTHONPATH/
# LD_LIBRARY_PATH into the extracted image trees /vroot (vLLM) and /proot (proxy).
# Assumes /vroot and /proot are already extracted (native tar) with exec bits
# restored. Logs -> /root/fix.log.
# ============================================================================
set +e
exec >>/root/fix.log 2>&1
echo "[H] === hostrun $(date -u) ==="
if [ -z "${WALLET:-}" ]; then
  echo "[H] ERROR: set WALLET to your tc1... payout address before running this script"
  exit 2
fi
MODEL_NAME="Qwen/Qwen3-8B"; MODEL_COMMIT="9c925d64d72725edaf899c6cb9c377fd0709d9c5"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq 2>/dev/null
apt-get install -y -qq --no-install-recommends build-essential gcc libc6-dev python3.10-dev curl ca-certificates 2>/dev/null
mkdir -p /vroot/usr/include/x86_64-linux-gnu/python3.10
cp -f /usr/include/x86_64-linux-gnu/python3.10/pyconfig.h /vroot/usr/include/x86_64-linux-gnu/python3.10/pyconfig.h 2>/dev/null
chmod -R a+rx /vroot/usr /vroot/bin /vroot/sbin /vroot/lib /vroot/lib64 /vroot/opt 2>/dev/null || true
chmod -R a+rx /proot/usr /proot/bin /proot/sbin /proot/lib /proot/lib64 /proot/opt 2>/dev/null || true

pkill -9 -f 'fix1[0-9].sh'; pkill -9 -f vllm_supervisor; pkill -9 -f 'vllm serve'; pkill -9 -f 'main.py'; sleep 3

VSP=/vroot/usr/local/lib/python3.10/dist-packages
ln -sfn vllm/sampling/proof "$VSP/proof"
VNV=$(ls -d $VSP/nvidia/*/lib 2>/dev/null | tr '\n' ':')
VLD="$VSP/torch/lib:$VNV/vroot/usr/lib/x86_64-linux-gnu:/vroot/lib/x86_64-linux-gnu:/usr/lib/x86_64-linux-gnu"

# make `vllm` (spawned by the supervisor) use the image's python
sed -i "1s|^#!.*|#!/vroot/usr/bin/python3.10|" /vroot/usr/local/bin/vllm 2>/dev/null

# ---- vLLM supervisor on the host --------------------------------------------
cat > /root/run_vllm_host.sh <<EOF
#!/usr/bin/env bash
set +e
export PYTHONHOME=/vroot/usr
export PYTHONPATH=$VSP:/vroot/usr/lib/python3.10
export LD_LIBRARY_PATH=$VLD
export PATH=/vroot/usr/local/bin:/vroot/usr/bin:/usr/bin:/bin
export HF_HUB_CACHE=/models/hub HF_HUB_ENABLE_HF_TRANSFER=1
export MAX_MODEL_LEN=2048 GPU_MEM_UTIL=0.90 API_KEY=aria-tsc
export VLLM_SWITCH_TIMEOUT_SEC=1800 VLLM_ENABLE_RESPONSES_API_STORE=1
export POW_PROCESSOR_MODE=cpp POW_PROCESSOR_FALLBACK=1
export POW_EGRESS_MODE=broker ZMQ_PUSH_HOST=127.0.0.1 ZMQ_PUSH_PORT=7002
export MODEL_NAME="$MODEL_NAME" MODEL_COMMIT="$MODEL_COMMIT"
export VLLM_HOST=0.0.0.0 VLLM_PORT=8000 VLLM_CONTROL_PORT=8001
export NVIDIA_VISIBLE_DEVICES=all NVIDIA_DRIVER_CAPABILITIES=compute,utility
cd /vroot/app && exec /vroot/usr/bin/python3.10 vllm_supervisor.py
EOF
chmod +x /root/run_vllm_host.sh
echo "[H] starting vLLM (host) ..."
( bash /root/run_vllm_host.sh 2>&1 | stdbuf -oL sed 's/^/[vllm] /' >>/root/fix.log ) &

ok=0
for i in $(seq 1 400); do curl -sf http://127.0.0.1:8000/health >/dev/null 2>&1 && { echo "[H] vLLM HEALTHY ${i}0s"; ok=1; break; }; sleep 10; done
[ "$ok" = 1 ] || echo "[H] WARN vLLM not healthy"

# ---- miner-proxy on the host ------------------------------------------------
cat > /root/run_proxy_host.sh <<EOF
#!/usr/bin/env bash
set +e
export PYTHONHOME=/proot/usr/local
export PYTHONPATH=/proot/app/src:/proot/usr/local/lib/python3.10/site-packages:/proot/usr/local/lib/python3.10/dist-packages:/proot/usr/lib/python3/dist-packages
export LD_LIBRARY_PATH=/proot/usr/local/lib:/proot/usr/lib/x86_64-linux-gnu:/proot/lib/x86_64-linux-gnu
export PATH=/proot/usr/local/bin:/proot/usr/bin:/usr/bin:/bin
export WORKER_MODE=broker STANDALONE_MODE=true MINING_ENABLED=true
export BROKER_WS_URL="wss://pool.ariabrain.com/tsc-pool/ws" X_WORKER_TOKEN="$WALLET"
export TARGET_URL="http://127.0.0.1:8000" BACKEND_CONTROL_URL="http://127.0.0.1:8001"
export API_KEY=aria-tsc MODEL_API_URL="https://pool.ariabrain.com/tsc-node-api" MODEL_API_KEY="super-secret-token"
export MODEL_DIFFICULTY_NORMALIZER=1000000 MAX_CONTEXT_WINDOW=2048 MAX_OUTPUT_TOKENS=2048
export MODEL_NAME="$MODEL_NAME" MODEL_COMMIT="$MODEL_COMMIT"
export PROOF_COLLECTOR_PORT=7002 ZMQ_PULL_PORT=7002 PROOF_CACHE_ENABLED=true POW_PROOF_VERSION=3
cd /proot/app/src && exec /proot/usr/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2 --library-path /proot/usr/local/lib:/proot/usr/lib/x86_64-linux-gnu:/proot/lib/x86_64-linux-gnu /proot/usr/local/bin/python3 main.py
EOF
chmod +x /root/run_proxy_host.sh
echo "[H] starting proxy (host) wallet=$WALLET ..."
bash /root/run_proxy_host.sh 2>&1 | stdbuf -oL sed 's/^/[proxy] /' >>/root/fix.log
echo "[H] proxy exited $(date -u)"; sleep infinity
