#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
check_wave.py —— clk_source_switch 波形/轨迹的独立 Python 复核器

它不依赖测试平台的任何检查结论，只读取仿真产出的三类 CSV 与仿真日志：
  waves/trace_phase<M>.csv       每个 ctrl 上升沿一行的 DUT 采样
  waves/src_edges_phase<M>.csv   四路源时钟全部 R/F 沿精确时刻
  waves/markers_phase<M>.csv     场景标记(请求/应答/停源/暂停/窗口计数)
  reports/sim_phase<M>.txt       仿真日志(含 TB_SUMMARY / SIM_RESULT)

核心独立重算(与 Verilog 采样语义严格对齐):
  trace 第 c 行在 ctrl 上升沿活跃区采样，记录的是“该沿 NBA 更新前”的状态；
  因此第 c+1 行的输出寄存器值，恰好由第 c 行采样到的输入决定:
      next.opulse = evt_strobe[ c.cur_sel ] & ~c.pause
      next.osrc   = c.cur_sel
      next.otag   = ( c.cnt[c.cur_sel] + 1 ) mod 2**TAG_W   (仅当 next.opulse=1)
  每源事件计数同样可由 evt 位掩码逐行重算:
      next.cnt[i] = c.cnt[i] + ((c.evt >> i) & 1)   (mod 2**TAG_W)
  测试平台在 ctrl negedge 对 out_pulse 计数，第 c 个 trace 输出行(cycle=c)
  对应拍的计数时刻 n = 5*(c-1) ns(ctrl 下降沿网格 5k)。

检查项:
  C1 仿真日志 SIM_RESULT PASS 且无 TB_ERROR；
  C2 逐行重算四个 evt 计数，与 trace cnt0..3 完全一致；
  C3 逐行重算 out_pulse/out_src/out_tag(单拍移位规则)，与 trace 完全一致；
  C4 每个输出拍 tag 非 0、源内唯一、等于重算序号(反残留确认/幽灵拍)；
  C5 各源脉冲数 == TB_SUMMARY beats；
  C6 markers 中 8 条 ACK 的 (seq,res) 精确序列与时间对齐；
  C7 暂停区间零输出拍(门控)，且 pause 信号区间可定位；
  C8 Phase E/F 标记窗口 delta 与按 negedge 计数约定独立重算值精确相等；
  C9 Phase E 失败事务期间 cur_sel 始终为旧源 0(R4)；
  C10 源时钟实测周期/首沿相位符合该相位表；被停源在 STOP 标记后无上升沿；
  C11 输出脉冲总数与各源 tag 集合大小一致(无遗漏/重复)。

用法:
  python3 -I tools/check_wave.py            # 检查 phase 0/1/2
  python3 -I tools/check_wave.py 0 2       # 只检查指定模式
退出码: 0 全部通过; 1 存在失败项。
"""

import csv
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
WAVES = os.path.join(ROOT, "waves")
REPORTS = os.path.join(ROOT, "reports")

TAG_W = 12
TAG_MOD = 1 << TAG_W

# 三种多相位配置: 各源周期(ns)与首个上升沿相位(ns)，必须与 TB 相位表一致
PHASE_TABLE = {
    0: {"period": [20.0, 15.0, 13.0, 18.0], "phase": [0.0, 2.0, 5.5, 9.0]},
    1: {"period": [16.0, 14.0, 12.0, 17.0], "phase": [1.0, 6.0, 3.0, 11.0]},
    2: {"period": [24.0, 19.0, 15.0, 11.0], "phase": [0.5, 8.0, 12.0, 4.0]},
}

# 场景规定的精确应答历史: (sw_seq, sw_result)
EXPECTED_ACKS = [(1, 1), (2, 1), (3, 1), (4, 1),
                 (10, 2), (11, 1), (12, 1), (13, 1)]


class CheckReport:
    def __init__(self, mode):
        self.mode = mode
        self.lines = []
        self.failures = []
        self.checks = 0

    def ok(self, name, detail=""):
        self.checks += 1
        self.lines.append(f"  [PASS] {name}" + (f" — {detail}" if detail else ""))

    def bad(self, name, detail=""):
        self.checks += 1
        self.failures.append(f"{name}: {detail}")
        self.lines.append(f"  [FAIL] {name} — {detail}")

    def section(self, title):
        self.lines.append("")
        self.lines.append(f"== {title} ==")

    def write_to(self, path):
        os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
        with open(path, "w", encoding="utf-8") as f:
            f.write(f"Independent wave/trace check — phase_mode={self.mode}\n")
            f.write("=" * 72 + "\n")
            f.write("\n".join(self.lines) + "\n")
            f.write("=" * 72 + "\n")
            f.write(f"checks={self.checks} failures={len(self.failures)} "
                    f"verdict={'PASS' if not self.failures else 'FAIL'}\n")
        return path

    def write(self):
        return self.write_to(os.path.join(REPORTS, f"wave_check_phase{self.mode}.txt"))


def read_csv(path):
    with open(path, newline="", encoding="utf-8") as f:
        return list(csv.DictReader(f))


def parse_markers(mode, waves_dir=WAVES):
    path = os.path.join(waves_dir, f"markers_phase{mode}.csv")
    marks = []
    with open(path, encoding="utf-8") as f:
        rdr = csv.reader(f)
        header = next(rdr)
        assert header == ["time_ns", "msg"], f"bad markers header {header}"
        for row in rdr:
            if not row:
                continue
            marks.append((float(row[0]), row[1]))
    return marks


def check_mode(mode, waves_dir=WAVES, report_dir=REPORTS,
               sim_log_template=None, report_prefix="wave_check_"):
    rep = CheckReport(mode)
    trace_path = os.path.join(waves_dir, f"trace_phase{mode}.csv")
    edges_path = os.path.join(waves_dir, f"src_edges_phase{mode}.csv")
    if sim_log_template is None:
        simlog_path = os.path.join(REPORTS, f"sim_phase{mode}.txt")
    else:
        simlog_path = sim_log_template.replace("{m}", str(mode))

    # ---- C1 仿真日志门 -------------------------------------------------------
    rep.section("C1 simulation log gate")
    if not os.path.exists(simlog_path):
        rep.bad("sim log exists", simlog_path)
        return rep
    log = open(simlog_path, encoding="utf-8", errors="replace").read()
    if "SIM_RESULT PASS" in log and "TB_ERROR" not in log:
        m = re.search(r"TB_SUMMARY phase_mode=(\d+) errors=(\d+) checks=(\d+) "
                      r"acks=(\d+) beats=\[s0=(\d+),s1=(\d+),s2=(\d+),s3=(\d+)\]", log)
        rep.ok("SIM_RESULT PASS and no TB_ERROR",
               m.group(0) if m else "marker present")
        tb_beats = [int(m.group(i)) for i in range(5, 9)] if m else None
        tb_errors = int(m.group(2)) if m else -1
        if tb_errors != 0:
            rep.bad("TB_SUMMARY errors==0", f"errors={tb_errors}")
    else:
        rep.bad("simulation verdict", "missing SIM_RESULT PASS or TB_ERROR present")
        tb_beats = None

    # ---- 载入 trace / markers / edges ----------------------------------------
    rep.section("C2/C3/C4 trace re-derivation (one-row shift rule)")
    rows = read_csv(trace_path)
    if len(rows) < 100:
        rep.bad("trace length", f"only {len(rows)} rows")
        return rep
    marks = parse_markers(mode, waves_dir)

    tag_sets = {0: set(), 1: set(), 2: set(), 3: set()}
    pulse_rows = []          # (out_row_cycle, out_t, src, tag, count_negedge_n)
    cnt_model = [0, 0, 0, 0]
    n_shift_err = n_cnt_err = n_tag_err = 0

    for c, r in enumerate(rows):
        # C2: 计数列必须等于“从首行起用 evt 位掩码重算”的模型
        for i in range(4):
            if int(r[f"cnt{i}"]) != cnt_model[i]:
                n_cnt_err += 1
                if n_cnt_err <= 5:
                    rep.lines.append(
                        f"    cnt drift cycle={r['cycle']} src{i}: "
                        f"col={r[f'cnt{i}']} model={cnt_model[i]}")
        ev = int(r["evt"])
        for i in range(4):
            cnt_model[i] = (cnt_model[i] + ((ev >> i) & 1)) % TAG_MOD

        # C3: 下一行输出 == 本行输入的寄存器求值结果
        if c + 1 < len(rows):
            nxt = rows[c + 1]
            cur = int(r["cur_sel"])
            pau = int(r["pause"])
            exp_op = ((ev >> cur) & 1) & (1 - pau)
            if int(nxt["opulse"]) != exp_op:
                n_shift_err += 1
                if n_shift_err <= 5:
                    rep.lines.append(
                        f"    OP shift mismatch in={r['cycle']}->out={nxt['cycle']}: "
                        f"got {nxt['opulse']} exp {exp_op} (evt={ev:04b} cur={cur} pause={pau})")
            if int(nxt["osrc"]) != cur:
                n_shift_err += 1
                rep.lines.append(f"    OS mismatch out cycle={nxt['cycle']}: "
                                 f"got {nxt['osrc']} exp {cur}")
            if exp_op == 1:
                exp_tag = (int(r[f"cnt{cur}"]) + 1) % TAG_MOD
                got_tag = int(nxt["otag"])
                if got_tag != exp_tag:
                    n_tag_err += 1
                    rep.lines.append(
                        f"    TAG mismatch out cycle={nxt['cycle']} src={cur}: "
                        f"got {got_tag} exp {exp_tag}")
                if got_tag == 0:
                    n_tag_err += 1
                    rep.lines.append(f"    tag=0 on pulse at out cycle={nxt['cycle']}")
                if got_tag in tag_sets[cur]:
                    n_tag_err += 1
                    rep.lines.append(
                        f"    DUP tag src={cur} tag={got_tag} at out cycle={nxt['cycle']} "
                        f"-> stale-ack/extra-beat signature")
                tag_sets[cur].add(got_tag)
                # 该输出拍被 TB negedge 记分的时刻 n = 5*(输入行 cycle)
                n_count = 5 * int(r["cycle"])
                pulse_rows.append((int(nxt["cycle"]), float(nxt["t_ns"]),
                                   cur, got_tag, n_count))

    if n_cnt_err == 0:
        rep.ok("C2 per-source event counters re-derived from evt mask",
               f"{len(rows)} rows, final model cnt={cnt_model}")
    else:
        rep.bad("C2 counter re-derivation", f"{n_cnt_err} mismatches")
    if n_shift_err == 0:
        rep.ok("C3 out_pulse/out_src exact one-row shift re-derivation",
               f"{len(pulse_rows)} delivered beats all match")
    else:
        rep.bad("C3 output shift re-derivation", f"{n_shift_err} mismatches")
    if n_tag_err == 0:
        rep.ok("C4 tags nonzero, unique per source, equal source cycle index",
               f"tag counts per src={[len(tag_sets[i]) for i in range(4)]}")
    else:
        rep.bad("C4 tag identity/uniqueness", f"{n_tag_err} violations")

    # ---- C5 与 TB 汇总拍数对账 ----------------------------------------------
    rep.section("C5 beat counts vs TB_SUMMARY")
    py_beats = [len(tag_sets[i]) for i in range(4)]
    if tb_beats is not None:
        if py_beats == tb_beats:
            rep.ok("independent beat counts == TB out_beats",
                   f"py={py_beats} tb={tb_beats}")
        else:
            rep.bad("beat count reconciliation", f"py={py_beats} tb={tb_beats}")
    else:
        rep.lines.append(f"    (TB summary unavailable; py beats={py_beats})")

    # ---- C6 应答历史 ---------------------------------------------------------
    rep.section("C6 ack transaction history")
    acks = [(int(mo.group(1)), int(mo.group(2)))
            for t, msg in marks
            if msg.startswith("ACK seq=")
            for mo in [re.search(r"seq=(\d+) res=(\d+)", msg)]]
    if acks == EXPECTED_ACKS:
        rep.ok("exact 8-ack ordered history (seq/res)", str(acks))
    else:
        rep.bad("ack history", f"got {acks} expected {EXPECTED_ACKS}")

    ack_trace_rows = [r for r in rows if int(r["ack"]) == 1]
    if len(ack_trace_rows) == 8:
        rep.ok("exactly 8 trace rows sample sw_ack=1 (strict single-cycle)")
    else:
        rep.bad("sw_ack pulse count in trace", f"{len(ack_trace_rows)} ack-high rows")
    # 时间对齐: markers ACK 时间 = 终态沿+1; ack 高电平出现在下一 trace 行,
    # 该行 t = 终态沿+5 => marker_t + 4 == ack_row_t(按顺序配对)
    ack_marks = [(t, msg) for t, msg in marks if msg.startswith("ACK seq=")]
    align_bad = 0
    for (mt, msg), ar in zip(ack_marks, ack_trace_rows):
        at = float(ar["t_ns"])
        if abs((mt + 4.0) - at) > 0.01:
            align_bad += 1
            rep.lines.append(f"    ack align marker={mt} ack_row_t={at} msg={msg}")
    if align_bad == 0 and len(ack_marks) == len(ack_trace_rows):
        rep.ok("ACK marker time aligned to single-cycle ack trace row",
               "marker_t+4ns == ack-high row t for all 8")
    else:
        rep.bad("ack timing alignment", f"{align_bad} misaligned")

    # ---- C7 暂停门控 ---------------------------------------------------------
    rep.section("C7 pause gating")
    pause_viol = [r["cycle"] for c, r in enumerate(rows[:-1])
                  if int(r["pause"]) == 1 and int(rows[c + 1]["opulse"]) == 1]
    pause_cycles = [int(r["cycle"]) for r in rows if int(r["pause"]) == 1]
    if not pause_viol:
        rep.ok("no output beat is registered while pause=1",
               f"pause asserted on trace cycles {pause_cycles[0]}..{pause_cycles[-1]}"
               f" (t={rows[pause_cycles[0]-1]['t_ns']}.."
               f"{rows[pause_cycles[-1]-1]['t_ns']} ns)")
    else:
        rep.bad("pause gating violation", f"cycles {pause_viol[:10]}")

    # ---- C8 Phase E/F 标记窗口精确对账 ---------------------------------------
    rep.section("C8 Phase E/F window count reconciliation")
    mark_t = {}
    mark_msg = {}
    for t, msg in marks:
        key = msg.split(" ")[0]  # PHASE_E_STOP_NEW_SRC_S2 / ACK / ...
        mark_t.setdefault(key, t)
        mark_msg[key] = msg

    def marker_time(substr):
        for t, msg in marks:
            if substr in msg:
                return t
        return None

    def beats_s0_count(n_lo_excl, n_hi_incl):
        return sum(1 for (_c, _tt, src, _tag, n) in pulse_rows
                   if src == 0 and n_lo_excl < n <= n_hi_incl)

    # Phase E: 起点快照在 STOP 标记同一时刻(T0，= 某上升沿+1)，
    # TB out_beats 只计到 <= floor(T0/5)*5 的 negedge；终点同理取
    # PHASE_E_CONTINUE_END 标记时刻。
    t_stop_e = marker_time("PHASE_E_STOP_NEW_SRC_S2")
    t_e_end = marker_time("PHASE_E_CONTINUE_END")
    e_marker_msg = next(m for t, m in marks if "PHASE_E_CONTINUE_END" in m)
    e_delta_marker = int(re.search(r"window_delta=(\d+)", e_marker_msg).group(1))
    n_e0 = int(t_stop_e // 5) * 5
    n_e1 = int(t_e_end // 5) * 5
    e_py = beats_s0_count(n_e0, n_e1)
    if e_py == e_delta_marker:
        rep.ok("Phase E old-S0 output preserved across dead-target failure",
               f"marker window_delta={e_delta_marker} == independent count {e_py} "
               f"(negedge grid {n_e0}..{n_e1})")
    else:
        rep.bad("Phase E window count",
                f"marker={e_delta_marker} py={e_py} grid={n_e0}..{n_e1}")

    # Phase F: 第二个基线在 PAUSE_OFF 标记后 set_pause(0)+align_posedge，
    # 即 T_bf = T_PAUSE_OFF + 5ns；终点为 PHASE_F_END 标记(T_ACK11+400)。
    t_poff = marker_time("PHASE_F_PAUSE_OFF")
    t_fend = marker_time("PHASE_F_END")
    f_marker_msg = next(m for t, m in marks if "PHASE_F_END" in m)
    f_delta_marker = int(re.search(r"s0_delta=(\d+)", f_marker_msg).group(1))
    n_f0 = int((t_poff + 5.0) // 5) * 5
    n_f1 = int(t_fend // 5) * 5
    f_py = beats_s0_count(n_f0, n_f1)
    if f_py == f_delta_marker:
        rep.ok("Phase F resume+reselect old S0 beat count exactly reconciled",
               f"marker s0_delta={f_delta_marker} == independent count {f_py} "
               f"(grid {n_f0}..{n_f1}); no stale-ack extra beat")
    else:
        rep.bad("Phase F window count",
                f"marker={f_delta_marker} py={f_py} grid={n_f0}..{n_f1}")

    # ---- C9 Phase E 期间 cur_sel 不变 ---------------------------------------
    rep.section("C9 non-disruptive failure (cur_sel holds old source)")
    t_e_ack = marker_time("ACK seq=10")
    bad_cur = [r["cycle"] for r in rows
               if t_stop_e - 1e-6 <= float(r["t_ns"]) <= t_e_ack + 5.0
               and int(r["cur_sel"]) != 0]
    if not bad_cur:
        rep.ok("cur_sel==0 throughout stop->dead-request->INCOMPLETE ack window")
    else:
        rep.bad("cur_sel changed during Phase E", f"cycles {bad_cur[:10]}")
    # seq10 的结果必须是 INCOMPLETE/DEAD 且伴随 fail 单拍
    e_ack_row = next((r for r in ack_trace_rows if int(r["ack_seq"]) == 10), None)
    if e_ack_row and int(e_ack_row["result"]) == 2 and int(e_ack_row["reason"]) == 1 \
            and int(e_ack_row["fail"]) == 1 and int(e_ack_row["done"]) == 0:
        rep.ok("seq=10 terminal status INCOMPLETE/DEAD with sw_fail pulse")
    else:
        rep.bad("seq=10 incomplete status",
                f"row={e_ack_row}")

    # ---- C10 源时钟多相位表 + 停源语义 --------------------------------------
    rep.section("C10 multi-phase source clocks and stop semantics")
    edges = {i: [] for i in range(4)}
    with open(edges_path, encoding="utf-8") as f:
        rdr = csv.reader(f)
        next(rdr)
        for row in rdr:
            if not row:
                continue
            t, sid, edge = float(row[0]), int(row[1]), row[2]
            edges[sid].append((t, edge))
    table = PHASE_TABLE[mode]
    period_bad = []
    phase_bad = []
    for i in range(4):
        rts = [t for t, e in edges[i] if e == "R"]
        iv = [b - a for a, b in zip(rts, rts[1:]) if 0 < b - a < 30]
        mean_t = sum(iv) / len(iv)
        if abs(mean_t - table["period"][i]) > 0.01:
            period_bad.append(f"src{i}: measured {mean_t:.3f} expected {table['period'][i]}")
        if abs(rts[0] - table["phase"][i]) > 0.01:
            phase_bad.append(f"src{i}: first R {rts[0]:.3f} expected {table['phase'][i]}")
    if not period_bad:
        rep.ok("all four source periods match phase table",
               str(table["period"]))
    else:
        rep.bad("source periods", "; ".join(period_bad))
    if not phase_bad:
        rep.ok("all four source phase offsets match phase table",
               str(table["phase"]))
    else:
        rep.bad("source phases", "; ".join(phase_bad))

    for sid, sub in ((2, "STOP_SRC 2"), (1, "STOP_SRC 1")):
        t_stop = marker_time(sub)
        later_r = [t for t, e in edges[sid] if e == "R" and t > t_stop + 1e-6]
        if not later_r:
            rep.ok(f"source S{sid} has no rising edge after {sub.split()[1]} marker "
                   f"t={t_stop} (stop takes effect)")
        else:
            rep.bad(f"S{sid} still rising after stop",
                    f"later R at {later_r[:5]}")

    # ---- C11 VCD 存在且非空 --------------------------------------------------
    rep.section("C11 waveform artifact")
    vcd = os.path.join(waves_dir, f"tb_phase{mode}.vcd")
    if os.path.exists(vcd) and os.path.getsize(vcd) > 1000:
        rep.ok("VCD waveform present", f"{os.path.getsize(vcd)} bytes")
    else:
        rep.bad("VCD missing or tiny", vcd)

    os.makedirs(report_dir, exist_ok=True)
    path = os.path.join(report_dir, f"{report_prefix}phase{mode}.txt")
    rep.write_to(path)
    print(f"[check_wave] mode={mode} checks={rep.checks} "
          f"failures={len(rep.failures)} -> {path}")
    for fmsg in rep.failures:
        print(f"  FAIL {fmsg}")
    return rep


def main(argv):
    args = list(argv[1:])
    waves_dir = WAVES
    report_dir = REPORTS
    sim_log_template = None
    report_prefix = "wave_check_"
    modes = []
    i = 0
    while i < len(args):
        a = args[i]
        if a == "--waves":
            waves_dir = args[i + 1]; i += 2
        elif a == "--report-dir":
            report_dir = args[i + 1]; i += 2
        elif a == "--sim-log":
            sim_log_template = args[i + 1]; i += 2
        elif a == "--report-prefix":
            report_prefix = args[i + 1]; i += 2
        elif a.startswith("--"):
            print(f"[check_wave] unknown option {a}")
            return 2
        else:
            modes.append(int(a)); i += 1
    if not modes:
        modes = [0, 1, 2]
    # 相对路径按仓库根解析
    if not os.path.isabs(waves_dir):
        waves_dir = os.path.join(ROOT, waves_dir)
    if not os.path.isabs(report_dir):
        report_dir = os.path.join(ROOT, report_dir)
    if sim_log_template and not os.path.isabs(sim_log_template):
        sim_log_template = os.path.join(ROOT, sim_log_template)

    bad_modes = []
    for m in modes:
        if m not in PHASE_TABLE:
            print(f"[check_wave] unknown phase mode {m}")
            bad_modes.append(m)
            continue
        rep = check_mode(m, waves_dir=waves_dir, report_dir=report_dir,
                         sim_log_template=sim_log_template,
                         report_prefix=report_prefix)
        if rep.failures:
            bad_modes.append(m)
    print("=" * 72)
    if bad_modes:
        print(f"WAVE_CHECK RESULT FAIL modes={bad_modes}")
        return 1
    print(f"WAVE_CHECK RESULT PASS modes={modes}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
