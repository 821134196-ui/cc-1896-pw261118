# 验证报告 —— clk_source_switch（任务 26.11/1896）

- 日期：2026-12-11（UTC 时间戳见各报告；最终全流程于本地 12:18–12:19 跑完）
- 被测设计：`rtl/clk_source_switch.v`（模块 `clk_source_switch`，Verilog-2001 子集）
- 验证入口：`bash run_all.sh`（仿真 → 综合 → 变异 → 渲染，四闸门全部 `rc=0`，控制台末尾 `RUN_ALL: ALL GATES GREEN` / `RUN_ALL_EXIT=0`）
- 工具链：Icarus Verilog 11.0 (`iverilog -g2012 -Wall`)、Yosys 0.23 (git 7ce5011c24b)、Python 3.11.2（checker 仅标准库，以 `python3 -I` 运行）、matplotlib 3.11.2（`.venv`，仅渲染）

本报告所有数字均为最终一次干净全流程的实测值，可由 `run_all.sh` 原样复现。

---

## 1. 需求覆盖总表

| 需求 | 实现位置 | 主要证据 | 结论 |
|---|---|---|---|
| R1 四路时钟可切换 | RTL 端口 `src_clk[3:0]`/`sw_req`/`sw_sel`/`sw_seq`；FSM `ST_IDLE/ST_WAIT`；OK 时 `cur_sel<=sw_sel` | 3 模式 × 8 笔事务；`reports/sim_phase{M}.txt`；`wave_check_phase{M}.txt` C6；`waves/waveform_phase{M}_full.png` | ✅ |
| R2 消费者只接受完整脉冲，带源身份/序号 | 源域 toggle→2-FF 同步→XOR 边沿 `evt_strobe`；转发器输出单拍 `out_pulse/out_src/out_tag` | TB 消费者 monitor（tag 公式 + 4096 位唯一性位图 + golden 记分板）；checker C2/C3/C4；`zoom_B` tag33→44 边界 | ✅ |
| R3 新源停止→可识别未完成结果 | `dead_cnt`/`src_alive`（48 ctrl 周期超时）；FSM 死源优先终结：`sw_result=2`+`sw_fail`+`sw_reason=1(DEAD)`+`sw_ack_seq` 回显；`SW_TIMEOUT=200` 兜底 `reason=2` | Phase E seq=10 三模式均 `(10,INCOMPLETE,DEAD)`；C6/C9；`zoom_E` | ✅（DEAD 路径三模式实测；TIMEOUT 为已实现兜底，未在本场景激励） |
| R4 旧源活时输出不断、`cur_sel` 保持 | 失败分支不赋值 `cur_sel`；转发器独立连续选通旧源 | C8 E 窗口计数 31/39/26 与 TB 标记逐模式相等；C9 全程 `cur_sel==0`；tag 连续 | ✅ |
| R5 暂停后重选旧源，残留确认不多拍 | 严格单拍终态 ack + 4 位 seq 回显 + **数据通路不引用任何 ack/FSM 信号** | Phase F 计数 21/26/18 精确对账 + tag 跳变；变异体三模式被 TB/checker 双杀死 | ✅ |
| R6 独立控制时钟 | `ctrl_clk` 5 ns；四源周期/相位独立表；CDC 同步 | 三模式相位表实测核对（C10）；`multiphase_clocks.png` | ✅ |
| R7 综合无锁存 + 多相位波形 | 全时序边沿 always、全赋值；Yosys 综合 + 网表/日志扫描；3 相位模式 × 多窗口波形 | `reports/synth_report.txt` `LATCH_FREE_VERDICT: PASS`；13 张 PNG+SVG、3 份 VCD、CSV | ✅ |

---

## 2. 仿真回归结果（TB 自检查）

TB：`tb/tb_clk_source_switch.v`，以 `+phase_mode=0|1|2` 选择三张源时钟周期/相位表；`ctrl_clk` 周期 5 ns；DUT 以 `TAG_W=12` 例化（模式 1 的 S0 全局累计事件达 267，8 位 tag 会回绕，故 TB 加宽到 12 并配 4096 位/源 tag 唯一性位图；RTL 默认参数仍为 8）。

每模式内置 **48 项运行时检查**（协议编码/单拍脉冲/seq 回显/golden 记分板/tag 公式与唯一性/X-Z/暂停对齐/`cur_sel` 监视/ACK 历史/看门狗），最终汇总：

| 模式 | 相位表 `[T0,T1,T2,T3]` ns | 初相 `[φ0..φ3]` ns | TB errors | checks | acks | 交付拍数 `[s0,s1,s2,s3]` | TB 计数的源上升沿 `[R0..R3]` | trace 行数 |
|---|---|---|---|---|---|---|---|---|
| 0 | [20,15,13,18] | [0,2,5.5,9] | **0** | 48 | 8 | [126,31,18,15]（合计 190） | [222,226,139,246] | 887 |
| 1 | [16,14,12,17] | [1,6,3,11] | **0** | 48 | 8 | [157,32,19,16]（合计 224） | [276,240,150,259] | 882 |
| 2 | [24,19,15,11] | [0.5,8,12,4] | **0** | 48 | 8 | [105,24,16,25]（合计 170） | [185,178,120,403] | 886 |

日志标记（三模式逐字一致的历史）：

```
TB_SUMMARY phase_mode=M errors=0 checks=48 acks=8 beats=[...] edges=[...]
SIM_RESULT PASS phase_mode=M checks=48
```

8 笔事务的精确有序历史（checker C6 独立断言）：

| # | seq | 阶段 | 目标 | 结果 | reason | 说明 |
|---|---|---|---|---|---|---|
| 1 | 1 | B | S0→S1 | OK(1) | 0 | 无缝边界，`zoom_B` tag33(S0)→44(S1) |
| 2 | 2 | C | →S3 | OK | 0 | ack@1103.5（mode0 时间，下同） |
| 3 | 3 | D | →S2 | OK | 0 | ack@1378.5 |
| 4 | 4 | D2 | →S0 | OK | 0 | ack@1603.5，回到旧源 |
| 5 | 10 | E | →**已停振 S2** | **INCOMPLETE(2)** | **DEAD(1)** | ack@2128.5 单拍 + `sw_fail`，`cur_sel` 保持 0 |
| 6 | 11 | F | 暂停后重选 S0 | OK | 0 | ack@2633.5；无残留 ack 多拍 |
| 7 | 12 | G | →S1 | OK | 0 | ack@3258.5；S1 于 3378.5 停振 |
| 8 | 13 | G | →S0 | OK | 0 | ack@4033.5 |

---

## 3. 独立 Python 波形复核（`tools/check_wave.py`，标准库）

复核器不读取 TB 的判定变量，只解析 `waves/` 下 CSV/VCD 与仿真日志，共 **18 条检查/模式，三模式均 `checks=18 failures=0 verdict=PASS`**：

| 组 | 检查内容 | mode0 实测 | mode1 | mode2 |
|---|---|---|---|---|
| C1 | 仿真日志含 `SIM_RESULT PASS` 且无 `TB_ERROR`；解析 TB_SUMMARY | PASS | PASS | PASS |
| C2 | 由 `evt` 掩码逐行重算四源计数（与 `cnt0..3` 列一致） | 887 行，末模型 `cnt=[216,218,130,239]` | 882 行 `[267,231,140,252]` | 886 行 `[180,172,112,391]` |
| C3 | 按“一行移位”对齐规则重算全部 `(opulse,osrc,otag)`，与 trace 逐行比对 | **190 拍全匹配，0 mismatch** | **224 拍** | **170 拍** |
| C4 | tag 非零、每源唯一、等于该源周期序号 | 每源 tag 计数 `[126,31,18,15]` | `[157,32,19,16]` | `[105,24,16,25]` |
| C5 | 独立拍数 == TB_SUMMARY `out_beats` | 一致 | 一致 | 一致 |
| C6 | 精确 8 元组应答历史；恰好 8 行 `sw_ack=1`（严格单拍）；marker 时间 `+4 ns` 对齐 ack 高电平行 | 3/3 PASS | 3/3 | 3/3 |
| C7 | 暂停区间内无任何输出拍（对齐后的暂停周期） | cycles 487..520（t=2432.5–2597.5 ns） | 485..518（2422.5–2587.5） | 486..519（2427.5–2592.5） |
| C8 | E/F 窗口计数用独立 negedge 网格重算并与 TB marker 差值对账 | E **31=31**（网格 1800..2425）；F **21=21**（2600..3030） | E **39=39**（1790..2415）；F **26=26**（2590..3015） | E **26=26**（1795..2420）；F **18=18**（2595..3025） |
| C9 | E 窗口全程 `cur_sel==0`；seq10 终态 `INCOMPLETE/DEAD` + `sw_fail` 单拍 | PASS | PASS | PASS |
| C10 | 从 `src_edges` 实测四源周期/初相等于相位表；STOP marker 后 S2/S1 无上升沿 | 周期 `[20,15,13,18]`、相位 `[0,2,5.5,9]`；S2 末次 R≤1803.5、S1≤3378.5 | `[16,14,12,17]`/`[1,6,3,11]`；停源时刻 1793.5 / 3363.5 | `[24,19,15,11]`/`[0.5,8,12,4]`；1798.5 / 3373.5 |
| C11 | VCD 波形存在且非空 | 159,638 B | 167,464 B | 167,885 B |

三模式合计 **2655 个 trace 行、584 个交付节拍三元组**被独立重算，零不一致。对齐约定（trace 第 i 行在 ctrl 上升沿活跃区采样，列值为上一沿注册、在 `[t_{i-1}, t_i]` 区间有效的寄存器输出；marker 在 posedge#1 记录，故 `marker_t+4 == ack 行 t`）由 TB 与 checker 双侧独立实现并互相印证。

报告文件：`reports/wave_check_phase0.txt`、`wave_check_phase1.txt`、`wave_check_phase2.txt`。

---

## 4. 变异测试（R5 的缺陷探测力证明）

变异体：`verification/mutants/clk_source_switch_stale_ack.v` —— 与交付 RTL **同名、同端口、同参数**，仅注入一个真实缺陷：

- 记录 seq=10 的 `sw_ack & sw_fail`（模拟残留/挂起确认 `mut_pending`）；
- 当 seq=11 的 OK 应答到来时，除正常数据通路外，强制 `mut_extra` 单拍并把转发器改为
  `out_pulse <= (evt_strobe[cur_sel] & ~pause) | mut_extra;`
  且该额外拍携带 `evt_count+1` 的 tag —— 即“暂停后重选旧源，因上一笔失败事务的残留确认多产生一拍”。

变异仿真在隔离目录 `verification/mutants/run/` 下运行（不污染正式 `waves/`），编译时**只含 TB + 变异体**（好 RTL 不参与）。捕获判据要求 TB 与独立 checker **同时**报警：

| 模式 | TB `TB_ERROR` 行数 | TB 判定 | 变异后 S0 拍数（好 RTL） | 幻影 tag 证据 | checker 退出码 / 关键 FAIL |
|---|---|---|---|---|---|
| 0 | 4 | `SIM_RESULT FAIL errors=4` | 127（好 126，**+1**） | t=2645 `tag=127 != src count=126 (phantom pulse)`；golden `DUT(p=1,tag=127) GOLD(p=0,tag=126)`；`DUP tag src=0 tag=127` | 1；C1 日志闸门、C3 移位重算 1 mismatch、C8 F 窗口 `marker=22 py=21` |
| 1 | 4 | FAIL errors=4 | 158（好 157，**+1**） | t=2630 `tag=157 != count=156`；记分板 mismatch；DUP | 1；C1/C3/C8（`marker=27 py=26`） |
| 2 | 5 | FAIL errors=5 | 106（好 105，**+1**） | t=2640 `tag=106 != count=105`；记分板 3 条 mismatch；DUP | 1；C1/C3/C8（`marker=19 py=18`） |

闸门结论（`reports/mutation_report.txt` 末尾）：

```
MUTATION_GATE: PASS — stale-ack extra-beat defect is detected by TB and
               the independent wave checker in all phase modes.
[run_mutation] Mutation gate PASS (mutant killed)
```

这同时验证了两件事：① 交付设计的 R5 结构防线（正常 RTL 数据通路不引用 ack，三模式零额外拍）；② 验证体系对该缺陷类具有真实检出能力（不是“永远绿色”的无效自检）。

---

## 5. 综合与无锁存器证据（R7）

脚本 `synth/run_synth.sh` → `yosys -s synth/synth.ys`（`read_verilog -sv` → `synth -top clk_source_switch -flatten` → `check` → `stat` → `write_verilog -noattr`）。

`reports/synth_report.txt`（2026-12-11T04:18:23Z）关键内容：

- Yosys `check` 两次均 `Found and reported 0 problems`；
- 网表 `reports/clk_source_switch_synth.v`：1113 行 / 40455 字节；
- **Cell 总数 490**：`$_DFFE_PN0P_` 92、`$_DFFE_PN1P_` 8、`$_DFF_PN0_` 22（时序单元合计 **122**）；组合单元 `$_ANDNOT_`74、`$_OR_`74、`$_XOR_`61、`$_NAND_`37、`$_MUX_`33、`$_AND_`31、`$_NOR_`16、`$_XNOR_`14、`$_NOT_`19、`$_ORNOT_`9；memories=0；
- 锁存证据扫描（三重）：
  1. 网表中 `$_?DLATCH*` 出现次数 = **0**；
  2. Yosys 日志中真实 latch 告警 = **0**（已排除每个设计都会出现的 `Executing PROC_DLATCH pass ...` 标准 pass 横幅）；
  3. 网表中非边沿敏感 `always` 块数 = **0**；
- 网表中边沿敏感 `always @(posedge/negedge ...)` 块 = **122**，与 122 个 DFF 类单元一一对应；
- 判定：`LATCH_FREE_VERDICT: PASS`，脚本据此退出 0。

RTL 侧的无锁存约定：所有 `reg` 在时钟块内先给默认值（脉冲输出在块顶置 0），异步复位与每个条件分支均完整赋值；FSM 为两段式风格的单进程时序逻辑 + 组合/时序输出默认。

---

## 6. 多相位波形证据（R7 的波形部分）

渲染器 `tools/render_wave.py` 直接从三份 CSV 重建波形（源时钟用 `src_edges` 精确沿，输出按“行区间”阶梯展开），Okabe–Ito 色盲安全固定色序（S0 `#0072B2` 蓝、S1 `#009E73` 绿、S2 `#E69F00` 橙、S3 `#CC79A7` 粉），PNG 130 dpi 且同步输出矢量 SVG。最终产物（`waves/`）：

| 图 | 内容与核查点 |
|---|---|
| `multiphase_clocks.png/.svg` | 3 行（模式 0/1/2）× 4 条错位源时钟，0–80 ns；周期/初相与相位表逐沿一致，三表相位关系明显不同 |
| `waveform_phase{M}_full.png/.svg`（M=0,1,2，21 轨道） | 全场景：ctrl_clk、四源时钟、rst_n/pause/sw_req、sw_sel/sw_seq/sw_busy/sw_ack/sw_done/sw_fail/sw_result/sw_reason、`cur_sel`、`src_alive[3:0]`、`evt_strobe[3:0]`、`out_pulse`、`out_src`；可见全部 8 笔事务、两次停源（S2@1803.5、S1@3378.5）、暂停阴影与死源期间输出静默 |
| `waveform_phase{M}_zoom_E.png/.svg`（15 轨道 + tag 标注） | 停 S2→`alive[2]` 超时拉低→REQ10→ACK10 `INC/DEAD`+fail 脉冲→`result=2`；`cur_sel` 全程 S0 色带；S0 tag 连续（模式0 77→115；模式1 95 起；模式2 64 起，左缘标签经视觉核查无裁切/重叠） |
| `waveform_phase{M}_zoom_F.png/.svg` | pause 区间底纹内零脉冲；tag 跨暂停跳变（模式0 115→125、模式1 143→155）；PAUSE_OFF/REQ11/ACK11 标记避让清晰；恢复后 tag 连续唯一至窗口末 |
| `waveform_phase{M}_zoom_B.png/.svg` | seq1 S0→S1 提交边界：tag 30/31/32（S0，20 ns  cadence）→ 边界对 **tag33（S0 最后完整周期）与 tag44（S1 自身序号的第一拍）** 背靠背无截短；`cur_sel` 色带在 ACK 线由蓝转绿，输出节拍 cadence 由 20 ns 变为 15 ns |

视觉核查采用“渲染→Read 图片→必要时 PIL 裁剪放大”的闭环，修复了初版的总线梳状边框/密标签（改为同值段合并 + 窗口感知单标签）、标签溢出（窗口过滤 + `clip_on` 策略）、边界 marker 标签叠印（像素级碰撞避让、标签带左右分列）、标题与旋转标签碰撞（顶部预留 1.55 in 标签带）等缺陷；最终对 mode0 三张 zoom、mode1/mode2 的 F/E 及三相位总图均逐张目视确认。

此外 `waves/tb_phase{M}.vcd`（约 160–168 KB）为 Icarus 原生 VCD，可用 GTKWave 等再查看全部层次信号。

---

## 7. 复现实验索引

```bash
cd /workspace
bash run_all.sh                 # 完整四闸门；控制台汇总写入 reports/run_all_console.txt
# 或分步：
bash sim/run_sim.sh             # iverilog 编译 + 3 模式仿真 + check_wave.py（reports/sim_phaseM.txt, wave_check_phaseM.txt）
bash synth/run_synth.sh         # Yosys 综合 + 锁存扫描（reports/synth_report.txt）
bash sim/run_mutation.sh        # 变异闸门（reports/mutation_report.txt, verification/mutants/）
bash sim/run_render.sh          # 13 张波形图（需要 matplotlib；自动使用 .venv 或创建之）
python3 -I tools/check_wave.py 0 1 2          # 单独重跑独立复核
.venv/bin/python tools/render_wave.py 0      # 只重绘模式 0
```

关键产物路径：

- 报告：`README.md`、`reports/verification_report.md`（本文件）、`reports/wave_check_phase{0,1,2}.txt`、`reports/synth_report.txt`、`reports/mutation_report.txt`、`reports/run_all_console.txt`
- 日志/编译：`reports/sim_phase{0,1,2}.txt`、`reports/compile_sim.txt`、`reports/synth_log.txt`、`verification/mutants/mut_sim_phase{0,1,2}.log`、`verification/mutants/compile_mut.txt`
- 数据/波形：`waves/trace_phase{M}.csv`（29 列）、`waves/src_edges_phase{M}.csv`、`waves/markers_phase{M}.csv`、`waves/tb_phase{M}.vcd`、`waves/*.png/.svg`
- 网表：`reports/clk_source_switch_synth.v`
- 变异体与隔离产物：`verification/mutants/clk_source_switch_stale_ack.v`、`verification/mutants/mut_wave_check_phase{M}.txt`、`verification/mutants/run/waves/`

环境备注：`vvp` 即使自检失败也可能返回 0，所有脚本以结果标记 grep 为判定；仿真必须以 `/workspace` 为 CWD（TB 使用相对 `waves/` 路径）；`*.log` 被 `.gitignore` 忽略，证据文本均以 `.txt` 保存；checker 与全部 shell 脚本不依赖第三方包。

## 8. 诚实声明的边界

1. R3 的 `TIMEOUT(sw_reason=2)` 终止分支在 RTL 中完整实现（`SW_TIMEOUT=200` 与 FSM 超时判断），但本回归场景通过“立即停振”稳定走 **DEAD(reason=1)** 路径并在三模式断言；未额外构造纯超时场景（增加第 9 笔应答会改变已被 checker 精确锁定的 8 元组历史）。
2. 验证针对交付的单一模块级 DUT 与其 TB/ checker；未做形式验证（formal）、门级时序仿真或工艺库映射——综合使用 Yosys 内置通用单元库，锁存判定是结构/网表扫描级证明。
3. 本次工作未执行 git commit（按约定仅在用户明确要求时提交）；当前分支 `pointwise-delivery` 的工作区包含全部新增交付文件。
