#!/usr/bin/env bash
# =============================================================================
# sim/run_sim.sh —— 编译并运行三种多相位模式的自检查仿真，再跑独立 Python 复核
#
# 用法: bash sim/run_sim.sh [mode ...]   (默认 0 1 2)
# 产物:
#   sim/tb.vvp
#   reports/sim_phase<M>.txt             仿真完整日志(含 TB_SUMMARY/SIM_RESULT)
#   waves/trace_phase<M>.csv / src_edges_phase<M>.csv / markers_phase<M>.csv
#   waves/tb_phase<M>.vcd
#   reports/wave_check_phase<M>.txt       独立复核报告
# 退出码: 全部模式仿真与独立复核均通过才为 0
# =============================================================================
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${ROOT}"

MODES=("$@")
[ ${#MODES[@]} -eq 0 ] && MODES=(0 1 2)

RTL="rtl/clk_source_switch.v"
TB="tb/tb_clk_source_switch.v"
VVP="sim/tb.vvp"

mkdir -p sim waves reports tools

echo "[run_sim] iverilog compile: ${TB} + ${RTL}"
if ! iverilog -g2012 -Wall -o "${VVP}" "${TB}" "${RTL}" > reports/compile_sim.txt 2>&1; then
  echo "[run_sim] COMPILE FAILED — see reports/compile_sim.txt"
  cat reports/compile_sim.txt
  exit 1
fi
if [ -s reports/compile_sim.txt ]; then
  echo "[run_sim] compile warnings/notes:"
  cat reports/compile_sim.txt
fi

sim_fail=0
for m in "${MODES[@]}"; do
  log="reports/sim_phase${m}.txt"
  echo "[run_sim] === phase_mode=${m} ==="
  vvp "${VVP}" "+phase_mode=${m}" > "${log}" 2>&1
  vvp_rc=$?
  summary="$(grep 'TB_SUMMARY' "${log}" | tail -1 || true)"
  result="$(grep 'SIM_RESULT' "${log}" | tail -1 || true)"
  echo "[run_sim] vvp_rc=${vvp_rc} ${summary}"
  echo "[run_sim] ${result}"
  if [ "${vvp_rc}" -ne 0 ] || ! grep -q "SIM_RESULT PASS" "${log}" || grep -q "TB_ERROR" "${log}"; then
    echo "[run_sim] phase ${m} FAILED; TB_ERROR lines:"
    grep "TB_ERROR" "${log}" | head -20 || true
    sim_fail=1
  fi
done

echo "[run_sim] === independent Python wave checker ==="
if python3 -I tools/check_wave.py "${MODES[@]}"; then
  checker_rc=0
else
  checker_rc=$?
  sim_fail=1
fi

if [ "${sim_fail}" -ne 0 ] || [ "${checker_rc}" -ne 0 ]; then
  echo "[run_sim] OVERALL FAIL (sim_fail=${sim_fail} checker_rc=${checker_rc})"
  exit 1
fi
echo "[run_sim] OVERALL PASS: modes=${MODES[*]}, TB self-checks + independent checker green"
exit 0
