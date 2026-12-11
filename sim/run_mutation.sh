#!/usr/bin/env bash
# =============================================================================
# sim/run_mutation.sh —— 变异测试: 用“残留确认多产一拍”变异体替换交付 RTL
#
# 变异体: verification/mutants/clk_source_switch_stale_ack.v
#   (与 rtl/clk_source_switch.v 同名同端口，注入 seq10 残留 ack 在 seq11
#    重选旧源后凭空产生一个额外 out_pulse 的缺陷)
#
# 为避免覆盖正式 waves/ 产物，变异仿真在 verification/mutants/run/ 下运行，
# 其 CSV/VCD 全部写入该目录的 waves/。
#
# 捕获判据(每个相位模式都必须满足):
#   1) TB 日志出现 TB_ERROR 且 SIM_RESULT FAIL(自检查平台捕获);
#   2) tools/check_wave.py 对变异波形复核退出码非 0(独立重算捕获)。
# 若变异体竟未被捕获，说明验证体系有漏检，本脚本以非 0 退出。
#
# 产出:
#   verification/mutants/compile_mut.txt
#   verification/mutants/mut_sim_phase<M>.log
#   verification/mutants/mut_wave_check_phase<M>.txt
#   reports/mutation_report.txt
# =============================================================================
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${ROOT}"

MUT="verification/mutants/clk_source_switch_stale_ack.v"
MUTDIR="verification/mutants"
RUNDIR="${MUTDIR}/run"
MODES=(0 1 2)

mkdir -p "${RUNDIR}/waves" "${MUTDIR}" reports

if [ ! -f "${MUT}" ]; then
  echo "[run_mutation] mutant missing: ${MUT}"
  exit 1
fi

echo "[run_mutation] compile TB + STALE-ACK mutant (good RTL NOT compiled)"
if ! iverilog -g2012 -Wall -o sim/tb_mut.vvp tb/tb_clk_source_switch.v "${MUT}" \
     > "${MUTDIR}/compile_mut.txt" 2>&1; then
  echo "[run_mutation] MUTANT COMPILE FAILED:"
  cat "${MUTDIR}/compile_mut.txt"
  exit 1
fi

: > reports/mutation_report.txt
overall_escaped=0

for m in "${MODES[@]}"; do
  log="${MUTDIR}/mut_sim_phase${m}.log"
  echo "[run_mutation] === mutant phase_mode=${m} (isolated CWD=${RUNDIR}) ==="
  ( cd "${RUNDIR}" && vvp "${ROOT}/sim/tb_mut.vvp" "+phase_mode=${m}" > "${ROOT}/${log}" 2>&1 )

  tb_err_n="$(grep -c 'TB_ERROR' "${log}" || true)"
  tb_result="$(grep 'SIM_RESULT' "${log}" | tail -1 || true)"
  tb_summary="$(grep 'TB_SUMMARY' "${log}" | tail -1 || true)"
  if grep -q 'SIM_RESULT FAIL' "${log}" && [ "${tb_err_n}" -gt 0 ]; then
    tb_caught=1
  else
    tb_caught=0
    overall_escaped=1
  fi
  echo "[run_mutation] TB: errors=${tb_err_n} ${tb_result}"
  echo "[run_mutation] ${tb_summary}"
  grep 'TB_ERROR' "${log}" | head -6 | sed 's/^/    /'

  python3 -I tools/check_wave.py "${m}" \
      --waves "${RUNDIR}/waves" \
      --report-dir "${MUTDIR}" \
      --sim-log "${MUTDIR}/mut_sim_phase{m}.log" \
      --report-prefix "mut_wave_check_" \
      > "${MUTDIR}/checker_stdout_phase${m}.txt" 2>&1
  chk_rc=$?
  if [ "${chk_rc}" -ne 0 ]; then
    chk_caught=1
    echo "[run_mutation] independent checker: CAUGHT (exit=${chk_rc})"
    grep -E 'FAIL' "${MUTDIR}/mut_wave_check_phase${m}.txt" | head -8 | sed 's/^/    /'
  else
    chk_caught=0
    overall_escaped=1
    echo "[run_mutation] independent checker: ESCAPED (exit=0)"
  fi

  {
    echo "mutant phase_mode=${m}"
    echo "  tb_error_lines      : ${tb_err_n}"
    echo "  tb_verdict          : ${tb_result}"
    echo "  tb_summary          : ${tb_summary}"
    echo "  tb_caught           : ${tb_caught} (need TB_ERROR + SIM_RESULT FAIL)"
    echo "  checker_exit        : ${chk_rc}"
    echo "  checker_caught      : ${chk_caught} (need nonzero)"
    echo "  first TB_ERRORs    :"
    grep 'TB_ERROR' "${log}" | head -8 | sed 's/^/    /'
    echo "  checker failures    :"
    grep -E '^\s*\[FAIL\]' "${MUTDIR}/mut_wave_check_phase${m}.txt" | head -12 | sed 's/^/    /'
    echo
  } >> reports/mutation_report.txt
done

{
  echo "Mutation testing summary — mutant: $(basename "${MUT}")"
  echo "=================================================="
  if [ "${overall_escaped}" -eq 0 ]; then
    echo "MUTATION_GATE: PASS — stale-ack extra-beat defect is detected by TB and"
    echo "               the independent wave checker in all phase modes."
  else
    echo "MUTATION_GATE: FAIL — at least one mode escaped detection."
  fi
} >> reports/mutation_report.txt

cat reports/mutation_report.txt

if [ "${overall_escaped}" -ne 0 ]; then
  echo "[run_mutation] MUTATION GATE FAILED (verification gap)"
  exit 1
fi
echo "[run_mutation] Mutation gate PASS (mutant killed)"
exit 0
