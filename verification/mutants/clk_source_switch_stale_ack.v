//==============================================================================
// clk_source_switch_stale_ack.v  —— 变异体(MUTANT，非交付 RTL)
//
// 本文件是 rtl/clk_source_switch.v 的缺陷注入孪生副本，模块名/端口/参数完全
// 一致，仅用于 mutation testing：验证自检查 TB 与 tools/check_wave.py 能够
// 捕获“暂停后重选旧源，残留确认多产生一拍”这一目标缺陷(R5)。
//
// 注入缺陷(见下方 MUTANT 块与转发通路中的 mut_extra):
//   seq=10 的 INCOMPLETE/DEAD 应答被错误锁存为电平残留 mut_pending；
//   Phase F 暂停->恢复->重选旧源 seq=11 的 OK 应答周期，残留确认泄漏，
//   在紧随其后、且 S0 无真实事件的 ctrl 沿凭空注册一个额外 out_pulse
//   (额外拍标签取当前计数+1，随后与真实 S0 周期标签撞号)。
// 交付版 rtl/clk_source_switch.v 不含本机制，转发条件仅为
//   evt_strobe[cur_sel] & ~pause，结构上与任何 ack 无关。
//==============================================================================
`timescale 1ns/1ps
// clk_source_switch.v
//
// 四路输入时钟来源可切换的脉冲转发模块
// ---------------------------------------------------------------------------
// 需求对应:
//   R1 四路输入时钟 src_clk[3:0]，来源可由 sw_req/sw_sel 切换；
//   R2 消费者只接受完整脉冲: 每个源时钟在两个相邻上升沿之间完成一个完整周期，
//      源域翻转寄存器 + 独立控制时钟(ctrl_clk)两级同步 + 边沿检测，只在确认
//      一个完整周期边界后产生 evt_strobe；输出 out_pulse 为 ctrl_clk 域单拍
//      干净选通，且携带该源的递增序号 out_tag，绝不输出残脉冲/毛刺；
//   R3 新来源停止时: 控制 FSM 在 WAIT 态通过存活监视器(src_alive)检测目标源
//      停振，或以 SW_TIMEOUT 兜底，结束本次切换并给出可识别的未完成结果
//      (sw_ack 单拍 + sw_result=RES_INCOMPLETE + sw_fail 单拍 + sw_reason)；
//      此时 cur_sel 保持旧源不变，转发通路全程继续送出旧源的完整脉冲，
//      不会丢掉整个输出；
//   R4 暂停(pause=1)后重选旧源: 每次请求带事务序号 sw_seq，结束应答
//      sw_ack_seq 原样回显；应答一律为 FSM 终态产生的单拍脉冲，不存在电平
//      残留确认标志；转发节拍只由“当前已提交源的完整周期事件 + !pause”
//      决定，与任何历史应答无关，因此残留确认不可能多产生一拍；
//   R5 全部时序逻辑、所有分支均有完整赋值，模块综合不推断锁存器；
//      控制 FSM 运行在独立 ctrl_clk，四个 src_clk 仅用于源域事件/存活建模。
//
// 时钟域:
//   - ctrl_clk : 独立控制时钟(命令/FSM/输出脉冲/状态)，TB 中取 5ns 周期；
//   - src_clk[i]: 四路相位/周期互不相同的输入时钟(多相位波形)。
//
// 结果编码 sw_result:
//   2'd0 RES_NONE       : 复位后尚无事务(或保持上一次结果直到新终态)
//   2'd1 RES_OK         : 切换成功，cur_sel 已提交到 sw_sel
//   2'd2 RES_INCOMPLETE : 切换请求未完成(目标停振/存活超时)，cur_sel 不变
// sw_reason:
//   2'd0 RSN_NONE / 2'd1 RSN_DEAD(目标不存活) / 2'd2 RSN_TIMEOUT(就绪超时)
//==============================================================================

module clk_source_switch #(
  parameter integer ALIVE_TIMEOUT = 48,  // ctrl 周期数内无源翻转 -> 判定停振
  parameter integer SW_TIMEOUT    = 200, // 切换等待上限(ctrl 周期)
  parameter integer SW_SETTLE      = 2,   // 请求接受后最短稳定等待(ctrl 周期)
  parameter integer TAG_W         = 8    // 每源脉冲序号位宽
)(
  // 独立控制时钟与异步低有效复位
  input  wire               ctrl_clk,
  input  wire               ctrl_rst_n,

  // 四路输入时钟来源(多相位、可不同周期)
  input  wire [3:0]         src_clk,

  // 切换命令接口(ctrl_clk 域)
  input  wire               sw_req,      // 单拍切换请求
  input  wire [1:0]         sw_sel,      // 目标源编号 0..3
  input  wire [3:0]         sw_seq,      // 请求事务标签(防残留确认错配)
  input  wire               pause,       // 1=暂停向消费者转发节拍

  // 切换应答/状态接口(ctrl_clk 域)
  output reg                sw_busy,     // 切换事务进行中
  output reg                sw_ack,      // 事务终态单拍应答
  output reg  [3:0]         sw_ack_seq,  // 回显被终结事务的 sw_seq
  output reg  [1:0]         sw_result,   // RES_* 结果码(保持到下一次终态)
  output reg  [1:0]         sw_reason,   // RSN_* 未完成原因
  output reg                sw_done,     // 单拍: 成功提交
  output reg                sw_fail,     // 单拍: 未完成
  output reg  [1:0]         cur_sel,     // 当前已提交的活动源

  // 面向消费者的完整脉冲流(ctrl_clk 域，每拍对应一个完整源周期)
  output reg                out_pulse,   // 单拍脉冲有效
  output reg  [1:0]         out_src,     // 本拍来自哪个源
  output reg  [TAG_W-1:0]   out_tag,     // 该源内 1 基完整周期序号(唯一)

  // 可观测性/自检用状态
  output wire [3:0]         src_alive,              // 各源存活(ctrl 域)
  output wire [3:0]         evt_strobe,             // 各源完整周期事件单拍选通
  output reg  [4*TAG_W-1:0] evt_count_flat         // 各源已观测完整周期计数
);

  //----------------------------------------------------------------------------
  // 常量
  //----------------------------------------------------------------------------
  localparam [1:0] ST_IDLE      = 2'd0;
  localparam [1:0] ST_WAIT      = 2'd1;

  localparam [1:0] RES_NONE     = 2'd0;
  localparam [1:0] RES_OK       = 2'd1;
  localparam [1:0] RES_INCOMPLETE= 2'd2;

  localparam [1:0] RSN_NONE     = 2'd0;
  localparam [1:0] RSN_DEAD     = 2'd1;
  localparam [1:0] RSN_TIMEOUT  = 2'd2;

  localparam [7:0] ALIVE_TMO    = ALIVE_TIMEOUT[7:0];
  localparam [8:0] SW_TMO       = SW_TIMEOUT[8:0];
  localparam [8:0] SW_SETTLE_C  = SW_SETTLE[8:0];

  //----------------------------------------------------------------------------
  // 每源: 源域翻转 -> ctrl 域两级同步 -> 边沿检测 -> 完整周期事件/存活计数
  // 说明: tog_s 在 src_clk 每个上升沿翻转一次，故其每次跳变都标记一个完整
  //       源时钟周期边界；ctrl_clk 显著快于所有 src_clk(见 TB 相位表)，
  //       同步链不会漏掉停振以外的活动。
  //----------------------------------------------------------------------------
  reg [7:0] dead_cnt [0:3];

  genvar gi;
  generate
    for (gi = 0; gi < 4; gi = gi + 1) begin : g_src_monitor

      reg tog_s;                 // 源时钟域翻转寄存器
      reg sync1, sync2, sync2d;  // ctrl 域同步/边沿检测

      // 源域: 每个 src_clk 上升沿翻转
      always @(posedge src_clk[gi] or negedge ctrl_rst_n) begin
        if (!ctrl_rst_n)
          tog_s <= 1'b0;
        else
          tog_s <= ~tog_s;
      end

      // ctrl 域: 两级同步 + 边沿检测 + 停振超时计数
      always @(posedge ctrl_clk or negedge ctrl_rst_n) begin
        if (!ctrl_rst_n) begin
          sync1    <= 1'b0;
          sync2    <= 1'b0;
          sync2d   <= 1'b0;
          dead_cnt[gi] <= ALIVE_TMO; // 复位后先判“不存活”，见到事件才清除
        end else begin
          sync1  <= tog_s;
          sync2  <= sync1;
          sync2d <= sync2;
          if (sync2 ^ sync2d)
            dead_cnt[gi] <= 8'd0;                 // 见到周期边界: 存活
          else if (dead_cnt[gi] < ALIVE_TMO)
            dead_cnt[gi] <= dead_cnt[gi] + 8'd1;  // 持续无事件: 走向超时
        end
      end

      // 完整周期事件选通(ctrl 域单拍)与存活状态
      assign evt_strobe[gi] = sync2 ^ sync2d;
      assign src_alive[gi]  = (dead_cnt[gi] < ALIVE_TMO);

      // 每源完整周期序号计数(供 out_tag 与 TB 记分板核对)
      always @(posedge ctrl_clk or negedge ctrl_rst_n) begin
        if (!ctrl_rst_n)
          evt_count_flat[gi*TAG_W +: TAG_W] <= {TAG_W{1'b0}};
        else if (sync2 ^ sync2d)
          evt_count_flat[gi*TAG_W +: TAG_W]
            <= evt_count_flat[gi*TAG_W +: TAG_W] + 1'b1;
      end
    end
  endgenerate

  //----------------------------------------------------------------------------
  // 切换控制 FSM(独立 ctrl_clk)
  //   IDLE: 接受 sw_req(仅在空闲时)，锁存目标源与事务序号，清就绪标记；
  //   WAIT: 目标必须在本事务期间产出至少一个“完整周期事件”(evt_strobe)且
  //         此刻仍存活，才允许成功提交 —— 即只切到被证明正在交付完整脉冲的源；
  //         - 目标不存活(停振/从未运行) -> INCOMPLETE/DEAD 终结，cur_sel 不变；
  //         - 等待超过 SW_TIMEOUT        -> INCOMPLETE/TIMEOUT 终结，cur_sel 不变；
  //         - 目标完整周期就绪且存活      -> OK 终结并在同一拍提交 cur_sel=target。
  //   失败路径全程不改动 cur_sel，旧源转发在整个挂起期间持续。
  //   所有应答脉冲在时钟块顶部默认拉低，仅终态拍拉高 -> 严格单拍、无残留。
  //----------------------------------------------------------------------------
  reg [1:0] state;
  reg [1:0] target;
  reg [3:0] ack_seq_r;
  reg [8:0] wait_cnt;
  reg       tgt_ready;   // 本事务内目标已产出完整周期事件(粘性)

  always @(posedge ctrl_clk or negedge ctrl_rst_n) begin
    if (!ctrl_rst_n) begin
      state       <= ST_IDLE;
      target      <= 2'd0;
      ack_seq_r   <= 4'd0;
      wait_cnt    <= 9'd0;
      sw_busy     <= 1'b0;
      sw_ack      <= 1'b0;
      sw_ack_seq  <= 4'd0;
      sw_result   <= RES_NONE;
      sw_reason   <= RSN_NONE;
      sw_done     <= 1'b0;
      sw_fail     <= 1'b0;
      cur_sel     <= 2'd0;      // 上电默认旧源 0
      tgt_ready   <= 1'b0;
    end else begin
      // 脉冲类输出默认每拍清零(只在终态拍置 1)，杜绝电平残留确认
      sw_ack   <= 1'b0;
      sw_done  <= 1'b0;
      sw_fail  <= 1'b0;

      case (state)
        ST_IDLE: begin
          sw_busy <= 1'b0;
          if (sw_req) begin
            // 新事务: 锁存本次序号；任何旧事务的应答/就绪状态都不再被引用
            state      <= ST_WAIT;
            sw_busy    <= 1'b1;
            target     <= sw_sel;
            ack_seq_r  <= sw_seq;
            wait_cnt   <= 9'd0;
            tgt_ready  <= 1'b0;
          end
        end

        ST_WAIT: begin
          // 先记录目标在本事务期间的完整周期证据(含当前拍正在出现的事件)
          if (evt_strobe[target])
            tgt_ready <= 1'b1;

          if (!src_alive[target]) begin
            // 新来源已停止(或从未运行): 可识别的未完成结果；
            // 不修改 cur_sel —— 旧源转发通路在整个事务期间未中断。
            state      <= ST_IDLE;
            sw_busy    <= 1'b0;
            sw_ack     <= 1'b1;
            sw_fail    <= 1'b1;
            sw_done    <= 1'b0;
            sw_ack_seq <= ack_seq_r;   // 只回显本事务序号
            sw_result  <= RES_INCOMPLETE;
            sw_reason  <= RSN_DEAD;
            wait_cnt   <= 9'd0;
            tgt_ready  <= 1'b0;
          end else if (wait_cnt >= SW_TMO) begin
            // 兜底: 目标长期不能给出完整周期就绪证据
            state      <= ST_IDLE;
            sw_busy    <= 1'b0;
            sw_ack     <= 1'b1;
            sw_fail    <= 1'b1;
            sw_done    <= 1'b0;
            sw_ack_seq <= ack_seq_r;
            sw_result  <= RES_INCOMPLETE;
            sw_reason  <= RSN_TIMEOUT;
            wait_cnt   <= 9'd0;
            tgt_ready  <= 1'b0;
          end else if ((tgt_ready || evt_strobe[target]) &&
                       (wait_cnt >= SW_SETTLE_C)) begin
            // 成功: 目标在本事务中交付过完整周期且当前存活，原子提交活动源；
            // cur_sel 在本沿更新；转发寄存器同一沿仍按旧 cur_sel 采样，
            // 切换边界两侧的每一拍都对应一个已确认的完整周期。
            // 触发就绪的那个目标事件作为“交接守卫周期”不重复转发，
            // 之后目标的下一个完整周期起进入消费者流(无残脉冲/无重复拍)。
            state      <= ST_IDLE;
            sw_busy    <= 1'b0;
            sw_ack     <= 1'b1;
            sw_done    <= 1'b1;
            sw_fail    <= 1'b0;
            sw_ack_seq <= ack_seq_r;
            sw_result  <= RES_OK;
            sw_reason  <= RSN_NONE;
            cur_sel    <= target;
            wait_cnt   <= 9'd0;
            tgt_ready  <= 1'b0;
          end else begin
            wait_cnt <= wait_cnt + 9'd1;
          end
        end

        default: begin
          // 非法状态自恢复到 IDLE(综合为完整 case，无锁存)
          state    <= ST_IDLE;
          sw_busy  <= 1'b0;
          wait_cnt <= 9'd0;
        end
      endcase
    end
  end

  //----------------------------------------------------------------------------
  // MUTANT 注入块开始: 残留确认 -> 额外一拍(交付 RTL 中没有此块)
  //   时序对齐: sw_ack/sw_done/sw_ack_seq 是终态沿 T 经 NBA 注册的输出，
  //   在 T+5ns 的下一个 ctrl 上升沿活跃区仍为高(随后被 FSM 默认清零)，
  //   因此本块在“ACK 高电平采样沿”识别事务，比终态沿晚一个 ctrl 周期。
  //   seq=10 失败应答置位 mut_pending 并保持(暂停不清)；seq=11 重选旧源
  //   OK 应答沿直接把 mut_extra 置 1 一个周期；转发器在再下一个沿采样到
  //   mut_extra=1，而该沿恰好选在 S0 无 evt 的采样槽(由相位表/场景固定)，
  //   于是产生一个不对应任何完整源周期的额外节拍。
  //----------------------------------------------------------------------------
  reg mut_pending;
  reg mut_extra;
  always @(posedge ctrl_clk or negedge ctrl_rst_n) begin
    if (!ctrl_rst_n) begin
      mut_pending <= 1'b0;
      mut_extra   <= 1'b0;
    end else begin
      mut_extra <= 1'b0; // 单拍默认
      // 捕获 seq=10 的 INCOMPLETE/DEAD 终态应答，错误地保留为电平残留
      if (sw_ack === 1'b1 && sw_fail === 1'b1 && sw_ack_seq === 4'd10)
        mut_pending <= 1'b1;
      // seq=11 重选旧源 S0 的 OK 应答: 残留确认泄漏为一个额外节拍
      if (mut_pending === 1'b1 && sw_ack === 1'b1 && sw_done === 1'b1 &&
          sw_ack_seq === 4'd11) begin
        mut_extra   <= 1'b1;
        mut_pending <= 1'b0;
      end
    end
  end
  // MUTANT 注入块结束
  //----------------------------------------------------------------------------

  //----------------------------------------------------------------------------
  // 完整脉冲转发通路
  //   交付版唯一节拍条件: evt_strobe[cur_sel] (当前已提交源的完整周期事件)
  //   且 pause==0。这里是纯寄存器输出，不引用 sw_ack/sw_done 等任何应答，
  //   所以“残留确认”在结构上不可能制造额外一拍。
  //   MUTANT: 输出条件与标签条件被注入 mut_extra，模拟残留确认多产一拍。
  //   out_tag 取该源事件计数的下一个序号(与 evt_count_flat 同沿自增，
  //   NBA 语义下读到的是旧值 K，故标签为 K+1 = 本事件的 1 基序号)。
  //----------------------------------------------------------------------------
  always @(posedge ctrl_clk or negedge ctrl_rst_n) begin
    if (!ctrl_rst_n) begin
      out_pulse <= 1'b0;
      out_src   <= 2'd0;
      out_tag   <= {TAG_W{1'b0}};
    end else begin
      out_pulse <= (evt_strobe[cur_sel] & ~pause) | mut_extra; // MUTANT
      out_src   <= cur_sel;
      if ((evt_strobe[cur_sel] & ~pause) || mut_extra)          // MUTANT
        out_tag <= evt_count_flat[cur_sel*TAG_W +: TAG_W] + 1'b1;
    end
  end

endmodule
