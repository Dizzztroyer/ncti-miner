#!/usr/bin/env bash
# ============================================================================
# Dev-fee patch for the miner-proxy — run INSIDE the proxy chroot (/proot) or
# on the extracted proxy tree BEFORE launching main.py.
#
# The stock miner-proxy mines 5% of the time (one 5-min round every 100 min) to
# the package-maintainer wallet (worker_client.py lines ~71-73). This patch:
#   * redirects the fee wallet to YOUR address  -> the "fee" rounds pay YOU
#   * lowers the fee window to 2% (120s / 6000s) instead of 5%
# Net effect: ~100% of mining credits your wallet.
#
# Runtime note: the image ships the COMPILED worker_client.so (the .py is
# whiteout-deleted). Python imports the .so ahead of the .py, so to make the
# edited .py take effect we DELETE the .so so Python falls back to the .py.
# ============================================================================
set -e
SRC="${1:-/app/src}"          # inside chroot: /app/src ; on host: /proot/app/src
if [ -z "${FEE_WALLET:-}" ]; then
  echo "set FEE_WALLET to your tc1... payout address before running this script"
  exit 2
fi
FEE_ROUND_SEC="${FEE_ROUND_SEC:-120}"   # 120/6000 = 2%   (was 300/6000 = 5%)

cd "$SRC"
[ -f worker_client.py ] || { echo "worker_client.py not found in $SRC"; exit 1; }
cp -n worker_client.py worker_client.py.orig 2>/dev/null || true

sed -i -E "s|self\._fee_wallet = \"tc1q[0-9a-z]+\"|self._fee_wallet = \"$FEE_WALLET\"|" worker_client.py
sed -i -E "s|self\._fee_round_sec = [0-9]+|self._fee_round_sec = $FEE_ROUND_SEC|" worker_client.py

echo "patched fee lines:"; grep -nE "_fee_wallet =|_fee_round_sec =" worker_client.py

# force the edited .py to be used instead of the compiled module
[ -f worker_client.so ] && mv worker_client.so worker_client.so.disabled && echo "disabled worker_client.so (edited .py now active)"
find . -name '__pycache__' -type d -prune -exec rm -rf {} + 2>/dev/null || true
echo "fee patch applied: wallet=$FEE_WALLET round=${FEE_ROUND_SEC}s (period 6000s => $(python3 -c "print(f'{$FEE_ROUND_SEC/6000*100:.1f}%')"))"
