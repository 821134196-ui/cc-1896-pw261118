#!/usr/bin/env bash
# =============================================================================
# run_all.sh —— 26.11/1896 clk_source_switch 端到端交付验证流水线
#
# 依次执行(每一步都是独立可复跑的脚本):
#   1) sim/run_sim.sh      Icarus 编译 + 3 个多相位模式自检查仿真
#                          + tools/check_wave.py 独立波形复核(18 组检查/模式)
#   2) synth/run_synth.sh  Yosys 模块级综合 + 无锁存器结构判定
#   3) sim/run_mutation.sh 变异测试: 残留 ack 多产一拍缺陷必须被 TB+ checker 杀死
#   4) sim/run_render.sh  多相位波形图(PNG+SVG)与三相位表总图
#
# 任何一步失败都以非 0 退出; 全部通过打印 ALL GATES GREEN。
# 日志类产物写入 reports/*.txt(*.log 被 .gitignore 忽略)。
#
# 用法: bash run_all.sh [--skip-mutation] [--skip-render]
# =============================================================================
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${ROOT}"

SKIP_MUTATION=0
SKIP_RENDER=0
for arg in "$@"; do
  case "${arg}" in
    --skip-mutation) SKIP_MUTATION=1 ;;
    --skip-render)    SKIP_RENDER=1 ;;
    -h|--help)
      grep '^#' "$0" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *) echo "[run_all] unknown argument: ${arg}"; exit 2 ;;
  esac
done

mkdir -p reports
STAGE_RC=()
STAGE_NAME=()

run_stage() {
  local name="$1"; shift
  echo
  echo "##############################################################################"
  echo "# STAGE: ${name}"
  echo "# CMD  : $*"
  echo "##############################################################################"
  bash "$@"
  local rc=$?
  STAGE_NAME+=("${name}")
  STAGE_RC+=("${rc}")
  echo "[run_all] stage '${name}' exit=${rc}"
  return "${rc}"
}

OVERALL=0

run_stage "1/4 simulation + independent wave check" sim/run_sim.sh || OVERALL=1

run_stage "2/4 Yosys synthesis latch-free gate" synth/run_synth.sh || OVERALL=1

if [ "${SKIP_MUTATION}" -eq 0 ]; then
  run_stage "3/4 stale-ack mutation gate" sim/run_mutation.sh || OVERALL=1
else
  echo "[run_all] stage 3/4 mutation SKIPPED (--skip-mutation)"
  STAGE_NAME+=("3/4 mutation"); STAGE_RC+=("SKIP")
fi

if [ "${SKIP_RENDER}" -eq 0 ]; then
  run_stage "4/4 multi-phase waveform rendering" sim/run_render.sh || OVERALL=1
else
  echo "[run_all] stage 4/4 render SKIPPED (--skip-render)"
  STAGE_NAME+=("4/4 render"); STAGE_RC+=("SKIP")
fi

echo
echo "============================================================================"
echo " RUN_ALL GATE SUMMARY  (root=${ROOT})"
echo "============================================================================"
i=0
for name in "${STAGE_NAME[@]}"; do
  printf '  %-42s rc=%s\n' "${name}" "${STAGE_RC[$i]}"
  i=$((i+1))
done

echo
echo "Key evidence:"
for f in reports/wave_check_phase0.txt reports/synth_report.txt reports/mutation_report.txt; do
  if [ -f "${f}" ]; then
    echo "  --- ${f}"; grep -E 'PASS|FAIL|verdict|Verdict|检查|checks|CHECKS' "${f}" | tail -4 | sed 's/^/      /'
  fi
done
echo "  --- waves/ figures:"
find waves -maxdepth 1 \( -name 'waveform_phase*_*.png' -o -name 'multiphase_clocks.png' \) | sort | sed 's/^/      /'

if [ "${OVERALL}" -ne 0 ]; then
  echo
  echo "RUN_ALL: FAIL — at least one gate failed; inspect reports/ and the stage output above."
  exit 1
fi
echo
echo "RUN_ALL: ALL GATES GREEN (simulation x3 modes, independent checker, synthesis latch-free,"
echo "         mutation killed in all modes, waveform figures rendered)."
exit 0
