# clk_source_switch —— 四路时钟来源可切换的完整脉冲转发器

任务（26.11/1896，原始需求）：

> 四路输入时钟的来源可切换，消费者只接受完整脉冲。新来源停止时，切换请求应给出可识别的未完成结果，旧来源尚活时不能丢掉整个输出；暂停后重选旧源不能因残留确认多产生一拍。使用独立控制时钟建模，模块级 Verilog 综合无锁存器，用多相位波形验证。

本仓库是该任务的完整、可复跑交付：**可综合 RTL + 自检查测试平台 + 独立 Python 波形复核器 + 变异测试 + Yosys 无锁存判定 + 三相位表多相位波形（PNG/SVG）+ 全部日志与报告**。

## 结论速览（最终一次 `bash run_all.sh`）

| 闸门 | 结果 | 关键数字 |
|---|---|---|
| 自检查仿真 × 3 相位模式 | ✅ PASS | 每模式 `errors=0 checks=48`，8 笔应答历史精确一致 |
| 独立波形复核 `tools/check_wave.py` | ✅ PASS | 每模式 **18 组检查 / 0 失败**；2655+ 条 trace 行逐行重算零误差 |
| Yosys 模块级综合 + 无锁存判定 | ✅ PASS | 490 cells，**0 个 `$_DLATCH`**，0 条锁存告警，122 个时序单元/122 个边沿 always |
| 残留确认变异测试 | ✅ 变异体被杀死 | 同一缺陷变异体在 **0/1/2 三个模式**均被 TB（4/4/5 条 TB_ERROR）与独立复核器（exit=1）捕获，变异闸门 PASS |
| 多相位波形渲染 | ✅ PASS | 12 张模式波形（full + zoom E/F/B，PNG@130dpi + SVG）+ 1 张三相位表总图 |

所有数字均来自 `reports/` 下的真实产物，可用下文命令原样复现。

## 需求逐条映射

| 编号 | 需求要点 | 设计实现（`rtl/clk_source_switch.v`） | 验证证据 |
|---|---|---|---|
| **R1** | 四路输入时钟来源可切换 | `src_clk[3:0]` 四个独立时钟输入；`sw_req/sw_sel[1:0]/sw_seq[3:0]` 在 `ctrl_clk` 域发起事务；两态 FSM `ST_IDLE→ST_WAIT`，成功时 `cur_sel<=sw_sel` | 3 模式 × 8 笔事务（seq 1/2/3/4/10/11/12/13）应答与 `cur_sel` 轨迹；`waveform_phase{M}_full.png` 的 `sw_sel/sw_seq/cur_sel` 轨道 |
| **R2** | 消费者只接受**完整脉冲**，无残脉冲/毛刺，节拍可识别来源与序号 | 每源在**源时钟上升沿翻转 toggle**（两次翻转界定一个完整源周期）→ 2 级同步器进 `ctrl_clk` 域 → XOR 边沿检测产生单拍 `evt_strobe[i]`；转发器只在确认完整周期边界后输出一拍 `out_pulse`，并携带 `out_src` 与该源 1 基唯一序号 `out_tag` | TB 消费者逐拍校验 tag 非零、`tag == evt_count_flat[src]+1`、4096 位/源唯一性位图；独立 checker C2/C3/C4 从 CSV 重算计数、输出三元组与 tag；`zoom_B` 可见 S0 tag33 → S1 tag44 的无缝边界对 |
| **R3** | 新来源停止时返回**可识别的未完成结果**，不挂死、不切到死源 | 每源存活监视器 `dead_cnt`（`ALIVE_TIMEOUT=48` 个 ctrl 周期无翻转即 `src_alive=0`）；FSM 在 WAIT 态**死源优先**终结：`sw_ack` 单拍 + `sw_result=2(INCOMPLETE)` + `sw_fail` 单拍 + `sw_reason=1(DEAD)` + 原样回显 `sw_ack_seq`；另有 `SW_TIMEOUT=200` 兜底给出 `reason=2(TIMEOUT)` | Phase E（seq=10→已停振的 S2）三模式均产生 `(seq10,res=2,reason=1,fail=1,cur=0)`；checker C6/C9、`zoom_E` 中 S2 停振→`alive[2]` 拉低→`result=2/fail` 脉冲 |
| **R4** | 旧来源尚活时，失败切换期间/之后**整个输出不断流**，`cur_sel` 保持旧源，不丢拍 | 失败终结**不提交** `cur_sel`（`cur_sel` 只在 OK 分支赋值）；转发通路独立运行，只要旧源有完整周期事件就继续选通 | checker C8 用独立网格计数核对 Phase E 窗口：TB 标记 `window_delta` 与 Python 重算 **31 / 39 / 26**（模式 0/1/2）完全相等；C9 确认整个 E 窗口 `cur_sel==0`；`zoom_E` tag 77→115（模式0）连续无缺口 |
| **R5** | 暂停后重选旧源，**残留确认不得多产生一拍** | 三重结构防线：① 应答全部是时钟块顶部默认 0 的**严格单拍脉冲**，无电平残留 ack；② 每事务 4 位 `sw_seq`，终态 `sw_ack_seq` 回显，TB/checker 做精确 8 元组历史比对；③ **数据通路在独立 always 块中只由 `evt_strobe[cur_sel] & ~pause` 决定，从不引用 ack/FSM 状态**——结构上不可能由确认产生节拍 | Phase F：pause 区间 tag 跳变（模式0 115→125、模式1 143→155、模式2 类似）证明暂停零拍、恢复后无额外拍；checker C8 F 窗口计数 **21/26/18** 与标记一致；**变异测试**注入“seq10 残留 ack 在 seq11 时凭空加一拍”的孪生模块，三模式均被 TB + checker 杀死（见下） |
| **R6** | 独立控制时钟建模 | `ctrl_clk`（TB 固定 5 ns 周期）承载命令/FSM/应答/输出寄存器；四个 `src_clk` 周期与相位各自独立（三张相位表），仅用于源域事件与存活建模；跨域全部经 2-FF 同步 | `multiphase_clocks.png/.svg` 与各图 `ctrl_clk` 轨道；checker C10 从 `src_edges` 精确重建并核对三表周期/相位 |
| **R7** | 模块级 Verilog 综合**无锁存器** + **多相位波形验证** | 全部时序为边沿敏感 always；所有 `reg` 在时钟块内有复位/默认/分支完整赋值；Yosys `synth -flatten + check + stat` 后扫描网表与日志 | `reports/synth_report.txt`：`LATCH_FREE_VERDICT: PASS`（0 DLATCH / 0 锁存告警 / 0 非时钟 always / 122 DFF）；三模式 × 4 场景窗口共 13 张波形图 + VCD + CSV |

> 说明：需求中 R3 的 `TIMEOUT` 分支（`sw_reason=2`）已在 RTL 实现并参数化，但本回归的确定性场景实际激励并断言的是 **DEAD** 路径（三模式全部覆盖）；`SW_TIMEOUT` 作为死源检测之外的第二道兜底。

## 架构与数据流

```
 src_clk[0..3] ──► 源域 toggle(tog_s，每上升沿翻转)
                      │  (各自独立周期/相位)
                      ▼
              2-FF 同步 sync1/sync2/sync2d  (@ctrl_clk)
                      │
          XOR 边沿 evt_strobe[i]=sync2^sync2d (单拍完整周期事件)
                      ├──► per-source 计数 evt_count_flat[i] (TAG_W 位)
                      └──► dead_cnt[i] ──► src_alive[i] (< ALIVE_TIMEOUT)

 sw_req/sw_sel/sw_seq/pause (@ctrl_clk)
                      │
                      ▼
            事务 FSM: IDLE ──req──► WAIT ──┬─ 目标不存活(死源优先) ─► ACK{result=2,reason=1, fail}
                                            ├─ wait_cnt≥SW_TIMEOUT ─► ACK{result=2,reason=2, fail}
                                            └─ 目标就绪/见到事件且 settle 够 ─► ACK{result=1,done}
                                                                                  │ cur_sel<=target
 转发器(独立 always 块，不看 ack/FSM):
   out_pulse <= evt_strobe[cur_sel] & ~pause;
   out_src   <= cur_sel;
   out_tag   <= evt_count_flat[cur_sel*TAG_W +: TAG_W] + 1;   // 1 基、每源唯一
```

关键设计取舍：

- **完整脉冲的定义**：源时钟 toggle 每两次翻转（一个完整周期）才在 ctrl 域产生一个 strobe；输出脉冲是 ctrl 域单拍干净选通，宽度恒为一个 `ctrl_clk` 周期，与源周期长短无关，因此切换边界不会出现截短/毛刺脉冲。
- **失败不破坏现状**：`cur_sel` 仅在 OK 终态提交；INCOMPLETE 只驱动状态/应答输出。
- **抗残留确认是结构性的**：输出节拍寄存器的输入表达式中没有任何 `sw_ack/sw_done/sw_fail/...` 信号；ack 即使异常也无法制造输出拍。R5 的验证不靠“相信 FSM 正确”，而靠变异体证明测试能抓住该缺陷类。
- **锁存器自由**：每个时钟块先给脉冲输出默认值 0，所有状态寄存器在异步复位与每个分支均有赋值；综合后网表只有 DFF 与组合单元。

## 接口与参数（`rtl/clk_source_switch.v`）

| 端口 | 方向 | 位宽 | 说明 |
|---|---|---|---|
| `ctrl_clk` | in | 1 | 独立控制时钟（TB 5 ns） |
| `ctrl_rst_n` | in | 1 | 异步低有效复位 |
| `src_clk[3:0]` | in | 4 | 四路来源时钟（多相位/多周期） |
| `sw_req` | in | 1 | 单拍切换请求 |
| `sw_sel` | in | 2 | 目标源 0..3 |
| `sw_seq` | in | 4 | 事务序号（应答回显，防错配） |
| `pause` | in | 1 | 1=暂停向消费者转发 |
| `sw_busy` | out | 1 | 事务进行中 |
| `sw_ack` | out | 1 | 终态单拍应答 |
| `sw_ack_seq` | out | 4 | 回显事务序号 |
| `sw_result` | out | 2 | 0=NONE / 1=OK / 2=INCOMPLETE |
| `sw_reason` | out | 2 | 0=- / 1=DEAD / 2=TIMEOUT |
| `sw_done` / `sw_fail` | out | 1 | 成功/未完成单拍脉冲 |
| `cur_sel` | out | 2 | 当前已提交源 |
| `out_pulse` | out | 1 | 消费者可见的完整脉冲（单拍） |
| `out_src` | out | 2 | 本拍源编号 |
| `out_tag` | out | `TAG_W` | 该源内 1 基周期序号 |
| `src_alive[3:0]` | out | 4 | 各源存活（观测） |
| `evt_strobe[3:0]` | out | 4 | 各源完整周期事件选通（观测） |
| `evt_count_flat` | out | `4*TAG_W` | 四源计数拼接（观测） |

参数：`ALIVE_TIMEOUT=48`（ctrl 周期）、`SW_TIMEOUT=200`、`SW_SETTLE=2`、`TAG_W=8`（RTL 默认；TB 以 `TAG_W=12` 例化以容纳模式 1 的 S0 累计计数 157+）。

## 目录结构

```
/workspace
├── run_all.sh                  # 一键全流程编排（仿真→综合→变异→渲染）
├── README.md                   # 本文件
├── rtl/
│   └── clk_source_switch.v     # 唯一交付 DUT（Verilog-2001 子集，288 行）
├── tb/
│   └── tb_clk_source_switch.v  # 自检查 TB（三相位模式 + 48 项检查/模式 +  golden 记分板）
├── tools/
│   ├── check_wave.py           # 独立 Python 波形复核器（仅标准库，18 组检查）
│   └── render_wave.py          # matplotlib 多相位波形渲染（PNG+SVG）
├── sim/
│   ├── run_sim.sh              # 编译 + 3 模式仿真 + checker
│   ├── run_mutation.sh         # 变异测试闸门
│   └── run_render.sh           # 渲染包装（自动准备 .venv/matplotlib）
├── synth/
│   ├── synth.ys                # Yosys 脚本
│   └── run_synth.sh            # 综合 + 无锁存结构判定
├── verification/mutants/
│   ├── clk_source_switch_stale_ack.v   # 同名同端口缺陷变异体（残留 ack 多一拍）
│   ├── mut_sim_phase<M>.log            # 变异仿真日志（*.log 被 gitignore，证据见 .txt）
│   ├── mut_wave_check_phase<M>.txt     # 变异波形复核报告
│   └── run/waves/                      # 变异隔离运行目录的 CSV/VCD
├── waves/                      # 正式产物：trace/edges/markers CSV、VCD、13 张图
└── reports/                    # 全部文本报告与综合网表（*.log 不入 git，报告用 .txt）
```

## 环境与运行

已验证工具链：**Icarus Verilog 11.0**（`iverilog -g2012 -Wall`）、**Yosys 0.23**、**Python 3.11.2**（checker 仅用标准库，`python3 -I` 即可）、**matplotlib 3.11.2**（仅渲染，仓库自带 `.venv`）。

```bash
# 一键全流程（约 2–4 分钟），任一闸门失败即非 0 退出
bash run_all.sh
# 可选：bash run_all.sh --skip-mutation | --skip-render

# 只跑仿真 + 独立复核（默认模式 0 1 2，也可指定）
bash sim/run_sim.sh
bash sim/run_sim.sh 0          # 只跑 phase_mode=0

# 只跑综合与无锁存判定
bash synth/run_synth.sh

# 只跑变异测试
bash sim/run_mutation.sh

# 只渲染波形（无参数=全部 13 张；可传模式号）
bash sim/run_render.sh
.venv/bin/python tools/render_wave.py 0
```

注意事项（本环境实测）：

- 仿真脚本以 `/workspace` 为 CWD 运行，因为 TB 用相对路径打开 `waves/...`；请始终从仓库根目录调用脚本。
- `vvp` 即使自检失败也可能返回 0，因此 `run_sim.sh` / `run_mutation.sh` 一律 grep `SIM_RESULT PASS` 与 `TB_ERROR` 标记判定，不依赖 vvp 退出码。
- `*.log` 被 `.gitignore` 忽略；人类可读证据统一落在 `reports/*.txt` 与 `verification/mutants/*.txt`。
- 直接调 checker 的示例：`python3 -I tools/check_wave.py 0 1 2`（支持 `--waves/--report-dir/--sim-log/--report-prefix`，变异脚本即用隔离路径调用）。

## 多相位表（`+phase_mode=M` 选择，checker C10 从边沿日志独立核对）

| 模式 | `src_clk[0]` 周期/初相 | S1 | S2 | S3 |
|---|---|---|---|---|
| 0 | 20 / 0.0 ns | 15 / 2.0 | 13 / 5.5 | 18 / 9.0 |
| 1 | 16 / 1.0 | 14 / 6.0 | 12 / 3.0 | 17 / 11.0 |
| 2 | 24 / 0.5 | 19 / 8.0 | 15 / 12.0 | 11 / 4.0 |

`ctrl_clk` 三模式均为 5 ns 周期。场景时序（模式 0 标记时间；各模式因沿对齐有 ±10 ns 级平移，checker 按各模式 markers 实际时间取窗）：

- **A/B**：复位释放 → S0 基线（348.5 ns 已有 11 拍）→ seq1 `S0→S1`（req 748.5 / ack 773.5 OK）——`zoom_B` 边界；
- **C/D**：seq2→S3（ack 1103.5）、seq3→S2（ack 1378.5）、seq4→S0（ack 1603.5）；
- **E（R3/R4）**：1803.5 停 S2 → 2113.5 seq10 请求死源 S2 → 2128.5 `INCOMPLETE/DEAD` 单拍失败应答，`cur_sel` 保持 0 → 2428.5 E 结束，S0 窗口 31 拍不中断；
- **F（R5）**：2428.5 `pause=1`（持续到 2598.5）→ 2603.5 seq11 重选旧源 S0 → 2633.5 OK；暂停期间 0 拍，恢复后 tag 125 起连续唯一；
- **G**：seq12→S1（ack 3258.5）→ 3378.5 停 S1 → seq13 回 S0（ack 4033.5）→ 4333.5 收尾。

每模式精确应答历史（checker C6 断言顺序与编码）：

```
[(1,OK),(2,OK),(3,OK),(4,OK),(10,INCOMPLETE),(11,OK),(12,OK),(13,OK)]
```

## 验证体系三层独立交叉

1. **TB 内自检（`tb/tb_clk_source_switch.v`，每模式 48 项）**：协议检查（单拍 ack、seq 回显、结果/原因编码）、golden 前向记分板（逐拍 `(pulse,src,tag)` 比对独立参考模型）、tag 公式与 4096 位唯一性位图、X/Z 检查、`pause` 对齐监视、Phase E `cur_sel` 监视、ACK 历史精确比对、看门狗。结果：三模式 `errors=0`。
2. **独立 Python 复核（`tools/check_wave.py`，18 组/模式）**：不依赖 TB 判定，直接读 CSV/VCD：C1 仿真日志闸门；C2 从 evt 掩码重算每源计数；C3 用“一行移位”对齐规则重算全部 `out_pulse/out_src/out_tag`（三模式合计 2655+ 行零 mismatch）；C4 tag 公式/非零/唯一；C5 与 TB_SUMMARY 拍数对账；C6 应答历史 + 恰好 8 个 ack 高电平行 + marker/ack 时间对齐（`marker_t+4 == ack_row_t`）；C7 暂停期零拍；C8 E/F 窗口计数独立网格对账；C9 E 窗口 `cur_sel==0` 与 seq10 状态；C10 三相位表周期/相位实测 + 停源后无上升沿；C11 VCD 存在。
3. **结构/变异证据**：Yosys 综合网表锁存扫描；同名缺陷变异体必须被前两层同时杀死（变异报告见 `reports/mutation_report.txt`）。

## 波形图清单（`waves/`，每张均有 PNG 与 SVG）

- `waveform_phase{0,1,2}_full` —— 全场景 21 轨道总览（时钟/复位/pause/命令/应答/结果/`cur_sel`/存活/事件/输出/`out_src`）；
- `waveform_phase{M}_zoom_E` —— Phase E：停 S2、`INCOMPLETE/DEAD`、`cur_sel` 保持 S0、tag 连续；
- `waveform_phase{M}_zoom_F` —— Phase F：暂停缺口（tag 跳变）→ 恢复 → seq11 重选旧源，逐 tag 标注；
- `waveform_phase{M}_zoom_B` —— Phase B：S0→S1 无缝边界对（tag33→44）；
- `multiphase_clocks` —— 三种相位/周期表下四路源时钟的精确沿重建总图。

绘图采用 Okabe–Ito 色盲安全固定色序，颜色始终跟随源编号（S0 蓝 / S1 绿 / S2 橙 / S3 粉），英文标签以避免环境缺中文字体。

## 主要证据文件

- 仿真日志：`reports/sim_phase{0,1,2}.txt`（含 `TB_SUMMARY` / `SIM_RESULT PASS`）、编译日志 `reports/compile_sim.txt`
- 独立复核：`reports/wave_check_phase{0,1,2}.txt`（`checks=18 failures=0 verdict=PASS`）
- 综合：`reports/synth_report.txt`、`reports/synth_log.txt`、`reports/clk_source_switch_synth.v`（网表）
- 变异：`reports/mutation_report.txt`、`verification/mutants/mut_wave_check_phase{M}.txt`、`verification/mutants/mut_sim_phase{M}.log`
- 原始波形数据：`waves/trace_phase{M}.csv`（29 列逐 ctrl 沿采样）、`waves/src_edges_phase{M}.csv`（源时钟精确 R/F 沿）、`waves/markers_phase{M}.csv`（场景标记）、`waves/tb_phase{M}.vcd`
- 详细数字与方法：`reports/verification_report.md`
- 一键流水线控制台：`reports/run_all_console.txt`
