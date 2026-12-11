#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
render_wave.py —— 从仿真 CSV 绘制多相位数字波形图(matplotlib)

输入(由 tb/tb_clk_source_switch.v 产出):
  waves/trace_phase<M>.csv     每个 ctrl 上升沿一行的信号采样
  waves/src_edges_phase<M>.csv 四路源时钟精确 R/F 沿
  waves/markers_phase<M>.csv   场景标记

输出(PNG @130dpi + 矢量 SVG):
  waves/waveform_phase<M>_full.png/.svg   全场景 21 轨道总览
  waves/waveform_phase<M>_zoom_E.png/.svg Phase E 停死源->INCOMPLETE->旧源不断流
  waves/waveform_phase<M>_zoom_F.png/.svg Phase F 暂停->恢复->重选旧源(标签逐拍)
  waves/waveform_phase<M>_zoom_B.png/.svg Phase B 无缝切换边界(相邻完整周期拍)
  waves/multiphase_clocks.png/.svg         三种相位表的四路源时钟相位关系

时间几何(与 check_wave.py 的对齐结论一致):
  trace 第 i 行在 ctrl 上升沿活跃区采样，列值是“上一沿注册、在
  [t_{i-1}, t_i] 区间有效”的寄存器输出；绘制时按此区间展开阶梯。
  源时钟直接用 src_edges 的精确沿重建，不依赖 trace 的 1-bit 采样列。

用法:
  .venv/bin/python tools/render_wave.py            # 全部模式 + 多相位总图
  .venv/bin/python tools/render_wave.py 0         # 只渲染 mode0
"""

import csv
import os
import sys

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
from matplotlib.patches import Rectangle
from matplotlib.transforms import blended_transform_factory

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
WAVES = os.path.join(ROOT, "waves")

# Okabe-Ito 色盲安全固定色序: 颜色跟随“实体(源编号)”, 全图一致
SRC_COLORS = ["#0072B2", "#009E73", "#E69F00", "#CC79A7"]
INK = "#1b1f23"
MUTED = "#5b6770"
GRID = "#d7dce2"
SHADE = "#e9edf3"
CTRL_COLOR = "#222222"
PAUSE_COLOR = "#6a51a3"
REQ_COLOR = "#08519c"
ACK_COLOR = "#333333"
OK_COLOR = "#009E73"
INC_COLOR = "#D55E00"
DEAD_COLOR = "#C0392B"
TAG_COLOR = "#8a3b00"
BUS_FILL = "#f4f6f8"

PHASE_TABLE = {
    0: {"period": [20.0, 15.0, 13.0, 18.0], "phase": [0.0, 2.0, 5.5, 9.0]},
    1: {"period": [16.0, 14.0, 12.0, 17.0], "phase": [1.0, 6.0, 3.0, 11.0]},
    2: {"period": [24.0, 19.0, 15.0, 11.0], "phase": [0.5, 8.0, 12.0, 4.0]},
}

MARKER_SHORT = [
    ("PHASE_E_STOP_NEW_SRC_S2", "STOP S2", "stop"),
    ("STOP_SRC 2", "STOP S2", "stop"),
    ("PHASE_E_REQ_TO_DEAD_S2", "REQ10 -> S2 dead", "req"),
    ("ACK seq=10", "ACK10 INC/DEAD", "fail"),
    ("PHASE_E_CONTINUE_END", "E: S0 stream OK", "ok"),
    ("PHASE_F_PAUSE_ON", "PAUSE ON", "pause"),
    ("PHASE_F_PAUSE_OFF", "PAUSE OFF", "pause"),
    ("RESELECT_OLD_S0_REQ", "REQ11 -> S0", "req"),
    ("ACK seq=11", "ACK11 OK", "ok"),
    ("PHASE_B_SW_TO_S1_REQ", "REQ1 -> S1", "req"),
    ("ACK seq=1 ", "ACK1 OK", "ok"),
    ("RESET_RELEASE", "RESET released", "reset"),
]
MARKER_STYLE = {
    "stop":   dict(color=INC_COLOR, ls="--"),
    "req":    dict(color=REQ_COLOR, ls="--"),
    "ok":     dict(color=OK_COLOR, ls="--"),
    "fail":   dict(color=DEAD_COLOR, ls="--"),
    "pause":  dict(color=PAUSE_COLOR, ls=":"),
    "reset":  dict(color=MUTED, ls="-."),
}


def load(mode):
    with open(os.path.join(WAVES, f"trace_phase{mode}.csv"), newline="", encoding="utf-8") as f:
        rows = list(csv.DictReader(f))
    marks = []
    with open(os.path.join(WAVES, f"markers_phase{mode}.csv"), encoding="utf-8") as f:
        rdr = csv.reader(f)
        next(rdr)
        for row in rdr:
            if row:
                marks.append((float(row[0]), row[1]))
    edges = {i: [] for i in range(4)}
    with open(os.path.join(WAVES, f"src_edges_phase{mode}.csv"), encoding="utf-8") as f:
        rdr = csv.reader(f)
        next(rdr)
        for row in rdr:
            if row:
                edges[int(row[1])].append((float(row[0]), row[2]))
    return rows, marks, edges


def col(rows, name):
    return [r[name] for r in rows]


def trace_times(rows):
    return [float(r["t_ns"]) for r in rows]


def step_polyline(times, values, ylo=0.28, yhi=0.72):
    """把'第 i 个采样值在 [t_{i-1}, t_i] 有效'展开为带垂直跳变的折线点。"""
    xs, ys = [], []
    n = len(times)
    for i, t in enumerate(times):
        s = 0.0 if i == 0 else times[i - 1]
        v = values[i]
        y = yhi if v in (1, "1", 1) else ylo
        xs.extend([s, t])
        ys.extend([y, y])
    return xs, ys


def clock_polyline(events, t_end=None, ylo=0.28, yhi=0.72):
    """从 (t,'R'/'F') 事件序列重建时钟折线(保持文件内顺序)。"""
    xs, ys = [0.0], [ylo]
    level = 0
    for t, e in events:
        new = 1 if e == "R" else 0
        if new == level and t == xs[-1]:
            continue
        xs.append(t); ys.append(yhi if level else ylo)   # 跳到事件前电平
        xs.append(t); ys.append(yhi if new else ylo)     # 事件时刻跳变
        level = new
    if t_end is not None and xs[-1] < t_end:
        xs.append(t_end); ys.append(yhi if level else ylo)
    return xs, ys


def high_intervals(times, values):
    """返回高电平段 [(start,end), ...](段约定同 step_polyline)。"""
    out = []
    n = len(times)
    for i, t in enumerate(times):
        if int(values[i]) == 1:
            s = 0.0 if i == 0 else times[i - 1]
            out.append((s, t))
    return out


def short_marker(msg):
    for key, short, kind in MARKER_SHORT:
        if key in msg:
            return short, kind
    return None, None


def draw_markers(axes, marks, t0, t1, top_ax, label=True, fontsize=7.5):
    seen = set()
    candidates = []
    for t, msg in marks:
        if not (t0 - 1e-6 <= t <= t1 + 1e-6):
            continue
        short, kind = short_marker(msg)
        if short is None:
            continue
        key = (round(t, 3), short)
        if key in seen:
            continue
        seen.add(key)
        candidates.append((t, short, kind))
    # 标记竖线始终画在真实时刻(即使标签避让，线不偏移)
    for t, _short, kind in candidates:
        st = MARKER_STYLE[kind]
        for ax in axes:
            ax.axvline(t, color=st["color"], ls=st["ls"], lw=1.0, alpha=0.55, zorder=1)
    if not label:
        return
    # 旋转 90° 后标签在像素层面是一条宽约一个字号的竖直带。
    # 对 x 坐标重叠的多个标签(如场景边界 E_END 与 F_PAUSE_ON 同一时刻)
    # 做 greedy 左右避让: 默认带在标记线左侧，冲突则依次右移一列。
    fig = top_ax.figure
    strip_w = fontsize * fig.dpi / 72.0 * 0.95
    gap = 4.0
    inv = top_ax.transData.inverted()
    occupied = []  # 已放置标签带的显示像素区间 (left, right)
    for t, short, kind in candidates:
        st = MARKER_STYLE[kind]
        xd = top_ax.transData.transform((t, 0.0))[0]
        level = 0
        anchor_px = xd
        strip = (anchor_px - strip_w, anchor_px)
        while any(not (strip[1] + gap <= o[0] or strip[0] - gap >= o[1])
                  for o in occupied):
            level += 1
            anchor_px = xd + level * (strip_w + gap)
            strip = (anchor_px - strip_w, anchor_px)
        occupied.append(strip)
        tx = inv.transform((anchor_px, 0.0))[0]
        trans = blended_transform_factory(top_ax.transData, top_ax.transAxes)
        top_ax.text(tx, 1.015, short, transform=trans, rotation=90,
                    fontsize=fontsize, color=st["color"], ha="left", va="bottom",
                    fontweight="bold", clip_on=False)


def shade_pause(ax, rows, t0, t1):
    ts = trace_times(rows)
    pv = [int(r["pause"]) for r in rows]
    for s, e in high_intervals(ts, pv):
        if e >= t0 and s <= t1:
            ax.axvspan(max(s, t0), min(e, t1), color=SHADE, zorder=0)


def lane_bit(ax, rows, name, cname, color=INK, lw=1.7, ylim=(0, 1), **kw):
    ts = trace_times(rows)
    vals = [int(r[cname]) for r in rows]
    xs, ys = step_polyline(ts, vals)
    ax.plot(xs, ys, color=color, lw=lw, zorder=3, solid_capstyle="butt")
    ax.set_ylim(*ylim)
    ax.set_ylabel(name, rotation=0, ha="right", va="center", fontsize=9,
                  fontweight="bold", color=INK)
    ax.set_yticks([])
    ax.grid(axis="x", color=GRID, lw=0.6, alpha=0.8)
    for sp in ("top", "right", "left"):
        ax.spines[sp].set_visible(False)
    ax.spines["bottom"].set_color(MUTED)
    ax.tick_params(axis="x", labelsize=8, colors=MUTED)


def lane_clock_ctrl(ax, t1, **kw):
    ev = []
    t = 0.0
    while t <= t1 + 5:
        ev.append((t + 2.5, "R"))
        ev.append((t + 5.0, "F"))
        t += 5.0
    xs, ys = clock_polyline(ev, t_end=t1)
    ax.plot(xs, ys, color=CTRL_COLOR, lw=1.3, zorder=3)
    ax.set_ylim(0, 1)
    ax.set_ylabel("ctrl_clk\n(5ns)", rotation=0, ha="right", va="center",
                   fontsize=8.5, fontweight="bold", color=CTRL_COLOR)
    ax.set_yticks([])
    ax.grid(axis="x", color=GRID, lw=0.6, alpha=0.8)
    for sp in ("top", "right", "left"):
        ax.spines[sp].set_visible(False)
    ax.spines["bottom"].set_color(MUTED)
    ax.tick_params(axis="x", labelsize=8, colors=MUTED)


def lane_src_clock(ax, sid, events, t1, compact=False):
    ev = [(t, e) for t, e in events[sid] if t <= t1 + 10]
    xs, ys = clock_polyline(ev, t_end=t1)
    c = SRC_COLORS[sid]
    ax.plot(xs, ys, color=c, lw=1.3 if compact else 1.6, zorder=3)
    ax.set_ylim(0, 1)
    tb = PHASE_TABLE  # noqa
    ax.set_ylabel(f"src_clk[{sid}]", rotation=0, ha="right", va="center",
                  fontsize=9, fontweight="bold", color=c)
    ax.set_yticks([])
    ax.grid(axis="x", color=GRID, lw=0.6, alpha=0.8)
    for sp in ("top", "right", "left"):
        ax.spines[sp].set_visible(False)
    ax.spines["bottom"].set_color(MUTED)
    ax.tick_params(axis="x", labelsize=8, colors=MUTED)


def lane_mask4(ax, rows, cname, name):
    """4 个独立 bit 轨迹在同一轨道内按源编号错位，颜色跟随源。"""
    ts = trace_times(rows)
    for i in range(4):
        bit = [(int(r[cname]) >> i) & 1 for r in rows]
        xs, ys0 = step_polyline(ts, bit, ylo=0.12, yhi=0.62)
        ys = [y + i * 1.05 for y in ys0]
        ax.plot(xs, ys, color=SRC_COLORS[i], lw=1.3, zorder=3)
    ax.set_ylim(-0.25, 4.5)
    ax.set_yticks([i * 1.05 + 0.37 for i in range(4)])
    ax.set_yticklabels([f"b{i}" for i in range(4)], fontsize=7,
                       color=MUTED)
    ax.set_ylabel(name, rotation=0, ha="right", va="center", fontsize=9,
                  fontweight="bold", color=INK)
    ax.grid(axis="x", color=GRID, lw=0.6, alpha=0.8)
    for sp in ("top", "right"):
        ax.spines[sp].set_visible(False)
    ax.spines["left"].set_color(MUTED)
    ax.spines["bottom"].set_color(MUTED)
    ax.tick_params(axis="x", labelsize=8, colors=MUTED)


def lane_bus(ax, rows, cname, name, color_fn=None, text_fn=None,
             min_text_width=5.0, fontsize=8, ylim=(0, 1), win=(0, 1e9)):
    ts = trace_times(rows)
    vals = [int(r[cname]) for r in rows]
    n = len(ts)
    # 段约定: 第 i 个采样值在 [s_i, t_i] 有效, s_0=0, s_i=t_{i-1}。
    # 先合并相邻同值段，避免每个 ctrl 行都画一条边框/标签(梳状伪影)。
    segs = []  # (s, e, value)
    for i, t in enumerate(ts):
        s = 0.0 if i == 0 else ts[i - 1]
        v = vals[i]
        if segs and segs[-1][2] == v and abs(segs[-1][1] - s) < 1e-9:
            segs[-1] = (segs[-1][0], t, v)
        else:
            segs.append((s, t, v))
    t0, t1 = win
    for s, e, v in segs:
        if e < t0 or s > t1:
            continue
        cs, ce = max(s, t0), min(e, t1)
        c = color_fn(v) if color_fn else MUTED
        ax.add_patch(Rectangle((cs, 0.24), max(ce - cs, 0.01), 0.52,
                               facecolor=c, alpha=0.16, edgecolor=c, lw=1.5,
                               zorder=2, clip_on=True))
        label = text_fn(v) if text_fn else str(v)
        ctr = (s + e) / 2.0
        if (e - s) >= min_text_width and label not in ("", "-") and t0 <= ctr <= t1:
            ax.text(ctr, 0.5, label, ha="center", va="center",
                    fontsize=fontsize, color=INK, zorder=4, clip_on=True,
                    fontweight="bold" if cname in ("cur_sel", "sw_result") else "normal")
    ax.set_ylim(*ylim)
    ax.set_ylabel(name, rotation=0, ha="right", va="center", fontsize=9,
                  fontweight="bold", color=INK)
    ax.set_yticks([])
    ax.grid(axis="x", color=GRID, lw=0.6, alpha=0.8)
    for sp in ("top", "right", "left"):
        ax.spines[sp].set_visible(False)
    ax.spines["bottom"].set_color(MUTED)
    ax.tick_params(axis="x", labelsize=8, colors=MUTED)


def lane_pulse(ax, rows, annotate_tags=False, tag_font=7.0, win=(0, 1e9)):
    ts = trace_times(rows)
    pv = [int(r["opulse"]) for r in rows]
    t0, t1 = win
    # 脉冲填充段
    for s, e in high_intervals(ts, pv):
        if e < t0 or s > t1:
            continue
        cs, ce = max(s, t0), min(e, t1)
        ax.add_patch(Rectangle((cs, 0.30), max(ce - cs, 0.01), 0.40,
                               facecolor=INC_COLOR, alpha=0.30,
                               edgecolor=INC_COLOR, lw=1.6, zorder=2,
                               clip_on=True))
    xs, ys = step_polyline(ts, pv, ylo=0.30, yhi=0.70)
    ax.plot(xs, ys, color=INC_COLOR, lw=2.0, zorder=3, solid_capstyle="butt",
            clip_on=True)
    if annotate_tags:
        for i, r in enumerate(rows):
            if int(r["opulse"]) == 1:
                s = 0.0 if i == 0 else ts[i - 1]
                ctr = (s + ts[i]) / 2.0
                if t0 <= ctr <= t1:
                    # 标签允许超出轴边界绘制(clip_on=False)，避免窗口边缘的
                    # 标签被脊线切成半个字符；标签位于轨道顶部，与中部 ylabel 不重叠。
                    ax.text(ctr, 0.86, r["otag"], ha="center", va="bottom",
                            fontsize=tag_font, color=TAG_COLOR, zorder=5,
                            fontweight="bold", clip_on=False)
    ax.set_ylim(0, 1.25 if annotate_tags else 1.0)
    ax.set_ylabel("out_pulse\ntag=src cycle#", rotation=0, ha="right",
                  va="center", fontsize=8.5, fontweight="bold", color=INC_COLOR)
    ax.set_yticks([])
    ax.grid(axis="x", color=GRID, lw=0.6, alpha=0.8)
    for sp in ("top", "right", "left"):
        ax.spines[sp].set_visible(False)
    ax.spines["bottom"].set_color(MUTED)
    ax.tick_params(axis="x", labelsize=8, colors=MUTED)


RESULT_COLORS = {0: "#c7ccd3", 1: OK_COLOR, 2: INC_COLOR}
RESULT_TXT = {0: "NONE", 1: "OK", 2: "INC"}
REASON_COLORS = {0: "#c7ccd3", 1: DEAD_COLOR, 2: "#E69F00"}
REASON_TXT = {0: "-", 1: "DEAD", 2: "TMO"}


def build_figure(mode, t0, t1, lanes, out_stem, title, marks, figsize,
                  marker_label=True, tag_annotate=False):
    rows, _marks, edges = load(mode)
    # 窗口裁剪用的行子集(绘图 helper 内部仍按全量行画，靠 xlim 裁剪；
    # 但标签/标注只在窗口内)
    n = len(lanes)
    fig, axes = plt.subplots(n, 1, sharex=True, figsize=figsize,
                             gridspec_kw={"hspace": 0.22})
    if n == 1:
        axes = [axes]
    top_ax = axes[0]

    for ax, spec in zip(axes, lanes):
        kind = spec["kind"]
        if kind == "ctrl_clk":
            lane_clock_ctrl(ax, t1)
        elif kind == "src_clk":
            lane_src_clock(ax, spec["id"], edges, t1, compact=spec.get("compact", False))
        elif kind == "bit":
            lane_bit(ax, rows, spec["name"], spec["col"],
                     color=spec.get("color", INK), lw=spec.get("lw", 1.7))
        elif kind == "mask4":
            lane_mask4(ax, rows, spec["col"], spec["name"])
        elif kind == "bus":
            if spec["col"] == "cur_sel" or spec["col"] == "out_src":
                cf = lambda v: SRC_COLORS[v & 3]
                tf = lambda v: f"S{v}"
            elif spec["col"] == "sw_result":
                cf = lambda v: RESULT_COLORS.get(v, MUTED)
                tf = lambda v: RESULT_TXT.get(v, str(v))
            elif spec["col"] == "sw_reason":
                cf = lambda v: REASON_COLORS.get(v, MUTED)
                tf = lambda v: REASON_TXT.get(v, str(v))
            else:
                cf = lambda v: MUTED
                tf = lambda v: str(v)
            lane_bus(ax, rows, spec["col"], spec["name"], color_fn=cf,
                     text_fn=tf, min_text_width=spec.get("min_w", 5.0),
                     fontsize=spec.get("fs", 8), win=(t0, t1))
        elif kind == "pulse":
            lane_pulse(ax, rows, annotate_tags=tag_annotate and spec.get("tags", True),
                       tag_font=spec.get("tagfs", 7.0), win=(t0, t1))
        # 暂停底纹铺在每条轨道
        if spec.get("shade_pause", True):
            shade_pause(ax, rows, t0, t1)

    for ax in axes:
        ax.set_xlim(t0, t1)
    axes[-1].set_xlabel("time (ns, ctrl_clk 5 ns period)", fontsize=10, color=INK)
    axes[-1].tick_params(axis="x", labelsize=9)

    # 顶部预留“旋转标记标签带 + 标题”，避免长标签伸入标题或被裁。
    # 必须在 draw_markers 的像素碰撞避让之前生效(transform 依赖最终轴位置)。
    if marker_label:
        top_band_in = 1.55
        top_frac = max(0.70, 1.0 - top_band_in / figsize[1])
        title_y = 1.0 - 0.30 / figsize[1]
    else:
        top_frac = 0.97
        title_y = 0.99
    fig.subplots_adjust(left=0.10, right=0.985, top=top_frac, bottom=0.055)

    draw_markers(axes, marks, t0, t1, top_ax, label=marker_label,
                 fontsize=7.5 if figsize[0] < 20 else 8)

    fig.suptitle(title, fontsize=14, fontweight="bold", color=INK, y=title_y)
    png = os.path.join(WAVES, out_stem + ".png")
    svg = os.path.join(WAVES, out_stem + ".svg")
    fig.savefig(png, dpi=130)
    fig.savefig(svg)
    plt.close(fig)
    print(f"[render] {os.path.relpath(png, ROOT)}  (+svg)")
    return png


def marker_time(marks, substr):
    for t, msg in marks:
        if substr in msg:
            return t
    return None


FULL_LANES = [
    {"kind": "ctrl_clk", "name": "ctrl"},
    {"kind": "src_clk", "id": 0},
    {"kind": "src_clk", "id": 1},
    {"kind": "src_clk", "id": 2},
    {"kind": "src_clk", "id": 3},
    {"kind": "bit", "name": "ctrl_rst_n", "col": "rst_n", "color": MUTED},
    {"kind": "bit", "name": "pause", "col": "pause", "color": PAUSE_COLOR, "lw": 2.0},
    {"kind": "bit", "name": "sw_req", "col": "req", "color": REQ_COLOR},
    {"kind": "bus", "name": "sw_sel", "col": "sel", "min_w": 8},
    {"kind": "bus", "name": "sw_seq", "col": "seq", "min_w": 6, "fs": 7},
    {"kind": "bit", "name": "sw_busy", "col": "busy", "color": "#444444"},
    {"kind": "bit", "name": "sw_ack", "col": "ack", "color": ACK_COLOR, "lw": 2.0},
    {"kind": "bit", "name": "sw_done", "col": "done", "color": OK_COLOR},
    {"kind": "bit", "name": "sw_fail", "col": "fail", "color": INC_COLOR},
    {"kind": "bus", "name": "sw_result", "col": "result", "min_w": 10},
    {"kind": "bus", "name": "sw_reason", "col": "reason", "min_w": 10},
    {"kind": "bus", "name": "cur_sel", "col": "cur_sel", "min_w": 8, "fs": 9},
    {"kind": "mask4", "name": "src_alive[3:0]", "col": "alive"},
    {"kind": "mask4", "name": "evt_strobe[3:0]", "col": "evt"},
    {"kind": "pulse", "name": "out_pulse", "tags": False},
    {"kind": "bus", "name": "out_src", "col": "osrc", "min_w": 6},
]

ZOOM_LANES = [
    {"kind": "ctrl_clk"},
    {"kind": "src_clk", "id": 0},
    {"kind": "src_clk", "id": 1},
    {"kind": "src_clk", "id": 2},
    {"kind": "src_clk", "id": 3},
    {"kind": "bit", "name": "pause", "col": "pause", "color": PAUSE_COLOR, "lw": 2.2},
    {"kind": "bit", "name": "sw_req", "col": "req", "color": REQ_COLOR, "lw": 2.0},
    {"kind": "bus", "name": "sw_seq", "col": "seq", "min_w": 4, "fs": 8},
    {"kind": "bit", "name": "sw_ack", "col": "ack", "color": ACK_COLOR, "lw": 2.2},
    {"kind": "bus", "name": "sw_result", "col": "result", "min_w": 8, "fs": 8},
    {"kind": "bit", "name": "sw_fail", "col": "fail", "color": INC_COLOR, "lw": 2.0},
    {"kind": "bus", "name": "cur_sel", "col": "cur_sel", "min_w": 6, "fs": 9},
    {"kind": "mask4", "name": "src_alive", "col": "alive"},
    {"kind": "pulse", "name": "out_pulse/tag", "tagfs": 7.5},
    {"kind": "bus", "name": "out_src", "col": "osrc", "min_w": 5, "fs": 8},
]


def render_mode(m):
    rows, marks, edges = load(m)
    t_last = float(rows[-1]["t_ns"]) + 10
    tbl = PHASE_TABLE[m]
    title_full = (f"clk_source_switch multi-phase regression — phase_mode={m} "
                  f"(src periods {tbl['period']} ns, phases {tbl['phase']} ns; "
                  f"ctrl 5 ns)")
    build_figure(m, 0.0, t_last, FULL_LANES, f"waveform_phase{m}_full",
                 title_full, marks, figsize=(22, 23), marker_label=True)

    # ---- Phase E 窗口: 停 S2 前 150ns ~ E 持续观察结束 -----------------------
    t_stop2 = marker_time(marks, "PHASE_E_STOP_NEW_SRC_S2")
    t_e_end = marker_time(marks, "PHASE_E_CONTINUE_END")
    build_figure(m, t_stop2 - 150.0, t_e_end + 15.0, ZOOM_LANES,
                 f"waveform_phase{m}_zoom_E",
                 f"Phase E (mode {m}): switch to STOPPED S2 -> "
                 f"INCOMPLETE/DEAD seq=10; cur_sel stays S0 and S0 pulses never stop",
                 marks, figsize=(19, 15), tag_annotate=True)

    # ---- Phase F 窗口: 暂停前 40ns ~ seq11 ACK 后 150ns ---------------------
    t_pon = marker_time(marks, "PHASE_F_PAUSE_ON")
    t_ack11 = marker_time(marks, "ACK seq=11")
    build_figure(m, t_pon - 40.0, t_ack11 + 150.0, ZOOM_LANES,
                 f"waveform_phase{m}_zoom_F",
                 f"Phase F (mode {m}): pause -> resume -> reselect OLD S0 seq=11; "
                 f"tags unique, no stale-ack extra beat",
                 marks, figsize=(19, 15), tag_annotate=True,
                 )

    # ---- Phase B 边界窗口: seq1 ACK 前后 ------------------------------------
    t_ack1 = marker_time(marks, "ACK seq=1 ")
    build_figure(m, t_ack1 - 60.0, t_ack1 + 95.0, ZOOM_LANES,
                 f"waveform_phase{m}_zoom_B",
                 f"Phase B boundary (mode {m}): S0->S1 seamless commit at ACK seq=1; "
                 f"adjacent beats are distinct complete cycles (tags shown)",
                 marks, figsize=(17, 15), tag_annotate=True)


def render_multiphase():
    fig, axes = plt.subplots(3, 1, sharex=True, figsize=(16, 10),
                             gridspec_kw={"hspace": 0.30})
    for ax, m in zip(axes, (0, 1, 2)):
        _rows, _marks, edges = load(m)
        tbl = PHASE_TABLE[m]
        for sid in range(4):
            ev = [(t, e) for t, e in edges[sid] if t <= 80.0]
            xs, ys0 = clock_polyline(ev, t_end=80.0, ylo=0.15, yhi=0.75)
            ys = [y + sid * 1.25 for y in ys0]
            ax.plot(xs, ys, color=SRC_COLORS[sid], lw=1.8, zorder=3)
            ax.text(-1.5, sid * 1.25 + 0.45, f"S{sid}", color=SRC_COLORS[sid],
                    fontsize=11, fontweight="bold", ha="right", va="center")
        ax.set_ylim(-0.3, 5.4)
        ax.set_yticks([])
        ax.set_xlim(0, 80)
        ax.grid(axis="x", color=GRID, lw=0.7)
        for sp in ("top", "right", "left"):
            ax.spines[sp].set_visible(False)
        ax.spines["bottom"].set_color(MUTED)
        ax.tick_params(axis="x", labelsize=9, colors=MUTED)
        ax.set_title(f"phase_mode={m}   periods={tbl['period']} ns   "
                     f"first rising phases={tbl['phase']} ns",
                     fontsize=11, fontweight="bold", color=INK, loc="left")
    axes[-1].set_xlabel("time (ns)", fontsize=11, color=INK)
    fig.suptitle("Four input clock sources — three multi-phase/period tables "
                 "(exact edge-log reconstruction)",
                 fontsize=15, fontweight="bold", color=INK, y=0.985)
    fig.subplots_adjust(left=0.06, right=0.985, top=0.92, bottom=0.07)
    for ext in ("png", "svg"):
        p = os.path.join(WAVES, f"multiphase_clocks.{ext}")
        fig.savefig(p, dpi=140 if ext == "png" else None)
        print(f"[render] {os.path.relpath(p, ROOT)}")
    plt.close(fig)


def main(argv):
    modes = [int(a) for a in argv[1:]] or [0, 1, 2]
    for m in modes:
        if m not in PHASE_TABLE:
            print(f"[render] unknown mode {m}")
            return 2
        render_mode(m)
    if not argv[1:]:
        render_multiphase()
    print("[render] done")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
