#!/usr/bin/env bash
# =============================================================================
# synth/run_synth.sh —— 运行 Yosys 综合并做“无锁存器”结构判定
#
# 产出:
#   reports/synth_log.txt              Yosys 完整日志
#   reports/clk_source_switch_synth.v  综合后 Verilog 网表
#   reports/synth_report.txt           人类可读综合/锁存判定报告
# 退出码: 综合成功且网表/日志中不存在任何锁存器证据才为 0
# =============================================================================
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${ROOT}"

mkdir -p reports synth

if ! command -v yosys >/dev/null 2>&1; then
  echo "[run_synth] yosys not found in PATH" | tee reports/synth_report.txt
  exit 1
fi

YOSYS_VER="$(yosys --version 2>&1 | head -1)"
echo "[run_synth] ${YOSYS_VER}"

# 清理旧网表，避免把历史产物误判成本次结果
rm -f reports/clk_source_switch_synth.v reports/synth_log.txt

if ! yosys -s synth/synth.ys -l reports/synth_log.txt > reports/synth_stdout.txt 2>&1; then
  echo "[run_synth] YOSYS FAILED — tail of log:"
  tail -40 reports/synth_log.txt reports/synth_stdout.txt
  exit 1
fi

NET="reports/clk_source_switch_synth.v"
if [ ! -s "${NET}" ]; then
  echo "[run_synth] synthesized netlist missing: ${NET}"
  exit 1
fi

# --- 锁存器证据扫描 -----------------------------------------------------------
# 1) 网表中的 Yosys 锁存单元($_DLATCH_* / $_DLATCH_P_/N_ 等)
dlatch_cells="$(grep -oE '\$_?DLATCH[A-Za-z0-9_]*' "${NET}" | sort | uniq -c || true)"
dlatch_n="$(grep -cE '\$_?DLATCH' "${NET}" || true)"
# 2) Yosys 日志中的“真实”锁存器告警。注意 PROC_DLATCH 是每个设计都会执行的
#    标准 pass 名("...pass (convert process syncs to latches)")，不是发现锁存；
#    只统计 warning/error/推断类命中，排除该 pass 横幅。
latch_log_hits="$(grep -inE 'latch' reports/synth_log.txt \
                   | grep -viE 'Executing PROC_DLATCH pass|PROC_DLATCH' || true)"
latch_log_n="$(printf '%s\n' "${latch_log_hits}" | grep -c . || true)"
# 3) 网表中是否存在非时钟 always( latch 推断的常见载体)
nonclock_always="$(grep -nE '^[[:space:]]*always' "${NET}" | grep -vE 'posedge|negedge' || true)"
# 4) 时序单元/时序进程计数(证明状态全部寄存器化)
dff_cells="$(awk '/Number of cells:/{f=1;next} f&&/\$_?DFF/{c+=$NF} /^$/{if(f)exit} END{print c+0}' reports/synth_log.txt)"
edge_always_n="$(grep -cE '^[[:space:]]*always @\(posedge|^[[:space:]]*always @\(negedge' "${NET}" || true)"

# 提取 stat 段落(模块单元统计)
stat_block="$(awk '/^Printing statistics\./{f=1} f{print} /^END PRINTING STATISTICS/{if(f)exit}' reports/synth_log.txt)"
[ -z "${stat_block}" ] && stat_block="$(grep -A40 '=== clk_source_switch ===' reports/synth_log.txt | head -45)"

{
  echo "clk_source_switch synthesis / latch-free report"
  echo "=================================================="
  echo "date_utc      : $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "tool          : ${YOSYS_VER}"
  echo "script        : synth/synth.ys"
  echo "rtl           : rtl/clk_source_switch.v"
  echo "netlist       : ${NET} ($(wc -l < "${NET}") lines, $(wc -c < "${NET}") bytes)"
  echo
  echo "--- Yosys stat (cell usage) ---"
  echo "${stat_block}"
  echo
  echo "--- latch evidence ---"
  echo "DLATCH cell occurrences in netlist : ${dlatch_n}"
  if [ -n "${dlatch_cells}" ]; then echo "${dlatch_cells}"; fi
  echo "real latch warnings in log        : ${latch_log_n} (PROC_DLATCH pass banner excluded)"
  if [ -n "${latch_log_hits}" ]; then echo "${latch_log_hits}"; fi
  echo "non-edge-sensitive always in netlist: $(printf '%s\n' "${nonclock_always}" | grep -c . || true)"
  if [ -n "${nonclock_always}" ]; then echo "${nonclock_always}"; fi
  echo "sequential DFF cells in stat       : ${dff_cells}"
  echo "edge-sensitive always blocks in netlist: ${edge_always_n}"
  echo
  if [ "${dlatch_n}" -eq 0 ] && [ "${latch_log_n}" -eq 0 ] && [ "$(printf '%s\n' "${nonclock_always}" | grep -c . || true)" -eq 0 ]; then
    echo "LATCH_FREE_VERDICT: PASS (no \$_DLATCH cell, no latch warning, no non-clock always)"
  else
    echo "LATCH_FREE_VERDICT: FAIL (latch evidence found)"
  fi
} > reports/synth_report.txt

cat reports/synth_report.txt

if [ "${dlatch_n}" -ne 0 ] || [ "${latch_log_n}" -ne 0 ] || [ -n "${nonclock_always}" ]; then
  echo "[run_synth] LATCH CHECK FAILED"
  exit 1
fi
echo "[run_synth] synthesis + latch-free gate PASS"
exit 0
