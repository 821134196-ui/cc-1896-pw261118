#!/usr/bin/env bash
# =============================================================================
# sim/run_render.sh —— 用 tools/render_wave.py 绘制全部多相位波形图
#
# 渲染依赖 matplotlib(仅绘图用; 仿真与独立复核只依赖 Python 标准库)。
# 优先使用仓库内 .venv; 若不存在则尝试系统 python3 的 matplotlib;
# 都没有时创建 .venv 并安装 matplotlib(需要网络或本地 wheel 缓存)。
#
# 用法: bash sim/run_render.sh [mode ...]   (默认无参数 => 全部模式 + 多相位总图)
# 产物: waves/waveform_phase<M>_{full,zoom_E,zoom_F,zoom_B}.png/.svg
#       waves/multiphase_clocks.png/.svg
# =============================================================================
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${ROOT}"

PY=""
if [ -x "${ROOT}/.venv/bin/python" ] && "${ROOT}/.venv/bin/python" -c "import matplotlib" 2>/dev/null; then
  PY="${ROOT}/.venv/bin/python"
elif python3 -c "import matplotlib" 2>/dev/null; then
  PY="python3"
else
  echo "[run_render] matplotlib not found; creating .venv and installing matplotlib ..."
  python3 -m venv "${ROOT}/.venv"
  if ! "${ROOT}/.venv/bin/pip" install --quiet matplotlib; then
    echo "[run_render] ERROR: failed to install matplotlib into .venv"
    exit 1
  fi
  PY="${ROOT}/.venv/bin/python"
fi
echo "[run_render] interpreter: ${PY} ($("${PY}" -c 'import matplotlib; print("matplotlib", matplotlib.__version__)'))"

if [ "$#" -eq 0 ]; then
  "${PY}" tools/render_wave.py
else
  for m in "$@"; do
    "${PY}" tools/render_wave.py "${m}"
  done
fi
rc=$?
if [ "${rc}" -ne 0 ]; then
  echo "[run_render] RENDER FAILED (rc=${rc})"
  exit 1
fi

png_n="$(find waves -maxdepth 1 -name 'waveform_phase*_*.png' | wc -l)"
multi_n="$(ls waves/multiphase_clocks.png 2>/dev/null | wc -l)"
echo "[run_render] rendered waveform PNGs: ${png_n} phase figures + multiphase=${multi_n}"
echo "[run_render] RENDER PASS"
exit 0
