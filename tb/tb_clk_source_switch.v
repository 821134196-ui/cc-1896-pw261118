//==============================================================================
// tb_clk_source_switch.v
//
// 四路多相位输入时钟切换 —— 自检查测试平台
//
// 运行(由 sim/run_sim.sh 驱动):
//   vvp sim/tb_clk_switch.vvp +phase_mode=0|1|2
//
// 三种相位表(phase_mode)对四路源时钟给出不同周期/相位偏移，用于多相位波形
// 回归；每个模式都执行同一组定向场景并做周期精确记分板核对。
//
// 产出:
//   waves/tb_phase<m>.vcd          完整波形(可 GTKWave 打开)
//   waves/trace_phase<m>.csv       每个 ctrl 上升沿一行的信号采样
//   waves/src_edges_phase<m>.csv    四路源时钟全部沿的精确时刻
//   waves/markers_phase<m>.csv     场景标记(请求/应答/停源/暂停)
//
// 退出判定: 日志中出现 "SIM_RESULT PASS" 且无 "TB_ERROR" 即通过；
//           tools/check_wave.py 还会独立重算一遍波形 trace。
//==============================================================================
`timescale 1ns/1ps

module tb_clk_source_switch;

  // 标签位宽取 12: 最密相位表(mode1 S0=16ns)全程源周期数约 280，
  // 8 位会在长回归中回绕并使唯一性记分板误报；12 位提供 4096 身份空间。
  localparam integer TAG_W = 12;

  //----------------------------------------------------------------------------
  // 时钟与复位
  //----------------------------------------------------------------------------
  reg         ctrl_clk;
  reg         ctrl_rst_n;
  reg  [3:0]  src_clk;

  // DUT 命令/状态
  reg         sw_req;
  reg  [1:0]  sw_sel;
  reg  [3:0]  sw_seq;
  reg         pause;

  wire        sw_busy;
  wire        sw_ack;
  wire [3:0]  sw_ack_seq;
  wire [1:0]  sw_result;
  wire [1:0]  sw_reason;
  wire        sw_done;
  wire        sw_fail;
  wire [1:0]  cur_sel;

  wire        out_pulse;
  wire [1:0]  out_src;
  wire [TAG_W-1:0] out_tag;

  wire [3:0]        src_alive;
  wire [3:0]        evt_strobe;
  wire [4*TAG_W-1:0] evt_count_flat;

  //----------------------------------------------------------------------------
  // 统计 / 检查
  //----------------------------------------------------------------------------
  integer phase_mode;
  integer errors;
  integer checks;
  integer ack_n;
  integer out_beats [0:3];   // 实际输出拍数(按源, negedge 稳定采样)
  integer src_edges [0:3];   // TB 独立统计的源上升沿数
  reg [3:0] ack_seq_log [0:31];
  reg [1:0] ack_res_log [0:31];
  reg [4095:0] tag_seen [0:3];   // TAG_W=12 -> 每源 4096 个标签位
  reg       e_pending_mon;   // Phase E 进行中: 期间 cur_sel 不得改变

  integer tfd, efd, mfd;
  integer cycle;

  // 尽早读取相位模式 plusarg，避免与文件打开的 initial 块产生顺序竞争
  initial begin
    integer pm0;
    pm0 = 0;
    if (!$value$plusargs("phase_mode=%d", pm0)) pm0 = 0;
    phase_mode = pm0;
  end

  //----------------------------------------------------------------------------
  // 相位/周期表: 三种多相位配置
  //----------------------------------------------------------------------------
  function real src_period;
    input integer id;
    begin
      if (phase_mode == 1) begin
        case (id)
          0: src_period = 16.0;
          1: src_period = 14.0;
          2: src_period = 12.0;
          default: src_period = 17.0; // id3
        endcase
      end else if (phase_mode == 2) begin
        case (id)
          0: src_period = 24.0;
          1: src_period = 19.0;
          2: src_period = 15.0;
          default: src_period = 11.0; // id3
        endcase
      end else begin
        case (id)
          0: src_period = 20.0;
          1: src_period = 15.0;
          2: src_period = 13.0;
          default: src_period = 18.0; // id3
        endcase
      end
    end
  endfunction

  function real src_phase;
    input integer id;
    begin
      if (phase_mode == 1) begin
        case (id)
          0: src_phase = 1.0;
          1: src_phase = 6.0;
          2: src_phase = 3.0;
          default: src_phase = 11.0; // id3
        endcase
      end else if (phase_mode == 2) begin
        case (id)
          0: src_phase = 0.5;
          1: src_phase = 8.0;
          2: src_phase = 12.0;
          default: src_phase = 4.0;  // id3
        endcase
      end else begin
        case (id)
          0: src_phase = 0.0;
          1: src_phase = 2.0;
          2: src_phase = 5.5;
          default: src_phase = 9.0;  // id3
        endcase
      end
    end
  endfunction

  // 独立控制时钟: 周期 5ns (200MHz)
  initial begin
    ctrl_clk = 1'b0;
    forever #2.5 ctrl_clk = ~ctrl_clk;
  end

  //----------------------------------------------------------------------------
  // 四路源时钟发生器(可通过 src_run[id]=0 停止, 停止后电平保持低)
  //----------------------------------------------------------------------------
  reg [3:0] src_run;
  initial begin : src_clock_gen
    integer pm;
    pm = 0;
    if (!$value$plusargs("phase_mode=%d", pm)) pm = 0;
    phase_mode = pm;
    src_run = 4'b1111;
    src_clk  = 4'b0000;

    fork
      begin : gen_src0
        src_clk[0] = 1'b0;
        #(src_phase(0));
        while (src_run[0]) begin
          src_clk[0] = 1'b1;
          #(src_period(0)/2.0);
          src_clk[0] = 1'b0;
          #(src_period(0)/2.0);
        end
        src_clk[0] = 1'b0;
      end
      begin : gen_src1
        src_clk[1] = 1'b0;
        #(src_phase(1));
        while (src_run[1]) begin
          src_clk[1] = 1'b1;
          #(src_period(1)/2.0);
          src_clk[1] = 1'b0;
          #(src_period(1)/2.0);
        end
        src_clk[1] = 1'b0;
      end
      begin : gen_src2
        src_clk[2] = 1'b0;
        #(src_phase(2));
        while (src_run[2]) begin
          src_clk[2] = 1'b1;
          #(src_period(2)/2.0);
          src_clk[2] = 1'b0;
          #(src_period(2)/2.0);
        end
        src_clk[2] = 1'b0;
      end
      begin : gen_src3
        src_clk[3] = 1'b0;
        #(src_phase(3));
        while (src_run[3]) begin
          src_clk[3] = 1'b1;
          #(src_period(3)/2.0);
          src_clk[3] = 1'b0;
          #(src_period(3)/2.0);
        end
        src_clk[3] = 1'b0;
      end
    join_none
  end

  //----------------------------------------------------------------------------
  // DUT
  //----------------------------------------------------------------------------
  clk_source_switch #(
    .ALIVE_TIMEOUT(48),
    .SW_TIMEOUT   (200),
    .SW_SETTLE    (2),
    .TAG_W        (TAG_W)
  ) dut (
    .ctrl_clk      (ctrl_clk),
    .ctrl_rst_n    (ctrl_rst_n),
    .src_clk       (src_clk),
    .sw_req        (sw_req),
    .sw_sel        (sw_sel),
    .sw_seq        (sw_seq),
    .pause         (pause),
    .sw_busy       (sw_busy),
    .sw_ack        (sw_ack),
    .sw_ack_seq    (sw_ack_seq),
    .sw_result     (sw_result),
    .sw_reason     (sw_reason),
    .sw_done       (sw_done),
    .sw_fail       (sw_fail),
    .cur_sel       (cur_sel),
    .out_pulse     (out_pulse),
    .out_src       (out_src),
    .out_tag       (out_tag),
    .src_alive     (src_alive),
    .evt_strobe    (evt_strobe),
    .evt_count_flat(evt_count_flat)
  );

  //----------------------------------------------------------------------------
  // 独立源沿计数 + 沿日志
  //----------------------------------------------------------------------------
  initial begin
    src_edges[0]=0; src_edges[1]=0; src_edges[2]=0; src_edges[3]=0;
    out_beats[0]=0; out_beats[1]=0; out_beats[2]=0; out_beats[3]=0;
    tag_seen[0]=4096'd0; tag_seen[1]=4096'd0;
    tag_seen[2]=4096'd0; tag_seen[3]=4096'd0;
    errors=0; checks=0; ack_n=0; cycle=0; e_pending_mon=1'b0;
  end

  always @(posedge src_clk[0]) begin src_edges[0] = src_edges[0] + 1; if (efd) $fwrite(efd,"%0.3f,0,R\n", $realtime); end
  always @(negedge src_clk[0]) begin if (efd) $fwrite(efd,"%0.3f,0,F\n", $realtime); end
  always @(posedge src_clk[1]) begin src_edges[1] = src_edges[1] + 1; if (efd) $fwrite(efd,"%0.3f,1,R\n", $realtime); end
  always @(negedge src_clk[1]) begin if (efd) $fwrite(efd,"%0.3f,1,F\n", $realtime); end
  always @(posedge src_clk[2]) begin src_edges[2] = src_edges[2] + 1; if (efd) $fwrite(efd,"%0.3f,2,R\n", $realtime); end
  always @(negedge src_clk[2]) begin if (efd) $fwrite(efd,"%0.3f,2,F\n", $realtime); end
  always @(posedge src_clk[3]) begin src_edges[3] = src_edges[3] + 1; if (efd) $fwrite(efd,"%0.3f,3,R\n", $realtime); end
  always @(negedge src_clk[3]) begin if (efd) $fwrite(efd,"%0.3f,3,F\n", $realtime); end

  //----------------------------------------------------------------------------
  // 消费者契约检查(在 ctrl negedge 采样，寄存器输出已稳定):
  //   每个 out_pulse 必须标签非 0、在该源内唯一(重复标签 = 残留确认多产拍)、
  //   且标签等于该源当前完整周期计数(必有真实源周期，杜绝幽灵拍)。
  //   切换边界允许旧源最后一拍与新源第一拍在相邻 ctrl 周期出现(标签/源不同、
  //   各自对应完整周期)，那不是残脉冲；逐周期黄金比对与 Python 重算兜底。
  //----------------------------------------------------------------------------
  always @(negedge ctrl_clk) begin
    if (ctrl_rst_n === 1'b1 && out_pulse === 1'b1) begin
      out_beats[out_src] = out_beats[out_src] + 1;
      if (out_tag == {TAG_W{1'b0}})
        report_error("consumer: out_tag=0 on pulse (not a complete pulse)");
      if (tag_seen[out_src][out_tag] === 1'b1)
        report_error($sformatf("consumer: DUP tag src=%0d tag=%0d -> extra beat from stale ack?",
                               out_src, out_tag));
      else
        tag_seen[out_src][out_tag] = 1'b1;
      if (out_tag !== evt_count_flat[out_src*TAG_W +: TAG_W])
        report_error($sformatf("consumer: tag=%0d != src count=%0d (phantom pulse)",
                               out_tag, evt_count_flat[out_src*TAG_W +: TAG_W]));
    end
  end

  // 暂停门控的“决策沿对齐”检查: posedge+1 时 out_pulse 已是该沿按当时
  // pause 采样后注册的新值；pause 由激励在 negedge 阻塞驱动，建立时间充足。
  always @(posedge ctrl_clk) begin
    #1;
    if (ctrl_rst_n === 1'b1 && pause === 1'b1 && out_pulse === 1'b1)
      report_error($sformatf("pause gate violation at t=%0.3f ns", $realtime));
  end

  // X 态检查(逐个信号 $isunknown; Icarus 11 对拼接表达式的 $isunknown 恒为 1)
  always @(posedge ctrl_clk) begin
    #1;
    if (ctrl_rst_n === 1'b1) begin
      if ($isunknown(sw_ack) || $isunknown(sw_done) || $isunknown(sw_fail) ||
          $isunknown(cur_sel) || $isunknown(out_pulse) || $isunknown(out_src) ||
          $isunknown(out_tag) || $isunknown(sw_result) || $isunknown(sw_reason) ||
          $isunknown(src_alive) || $isunknown(evt_strobe))
        report_error("DUT outputs contain X/Z");
    end
  end

  // Phase E 监视: 失败切换挂起期间 cur_sel 必须始终是旧源 0
  always @(posedge ctrl_clk) begin
    #1;
    if (e_pending_mon === 1'b1 && cur_sel !== 2'd0)
      report_error("PhaseE: cur_sel changed while switch to dead new source pending");
  end

  // 应答历史采集(证明旧应答不会重复出现)
  always @(posedge ctrl_clk) begin
    #1;
    if (sw_ack === 1'b1) begin
      ack_seq_log[ack_n] = sw_ack_seq;
      ack_res_log[ack_n] = sw_result;
      ack_n = ack_n + 1;
      mark($sformatf("ACK seq=%0d res=%0d reason=%0d done=%0d fail=%0d cur=%0d",
                     sw_ack_seq, sw_result, sw_reason, sw_done, sw_fail, cur_sel));
    end
  end

  //----------------------------------------------------------------------------
  // 周期精确黄金参考模型(与 DUT 转发通路同规格的独立写法)
  //   若 DUT 因残留确认注入额外节拍，这里逐周期比对立即失配。
  //----------------------------------------------------------------------------
  reg g_pulse;
  reg [1:0] g_src;
  reg [TAG_W-1:0] g_tag;
  always @(posedge ctrl_clk or negedge ctrl_rst_n) begin
    if (!ctrl_rst_n) begin
      g_pulse <= 1'b0; g_src <= 2'd0; g_tag <= {TAG_W{1'b0}};
    end else begin
      g_pulse <= evt_strobe[cur_sel] & ~pause;
      g_src   <= cur_sel;
      if (evt_strobe[cur_sel] & ~pause)
        g_tag <= evt_count_flat[cur_sel*TAG_W +: TAG_W] + 1'b1;
    end
  end
  always @(negedge ctrl_clk) begin
    if (ctrl_rst_n === 1'b1) begin
      if (out_pulse !== g_pulse || out_src !== g_src || out_tag !== g_tag)
        report_error($sformatf("scoreboard mismatch t=%0.3f: DUT(p=%b,s=%0d,tag=%0d) GOLD(p=%b,s=%0d,tag=%0d)",
                              $realtime, out_pulse, out_src, out_tag,
                              g_pulse, g_src, g_tag));
    end
  end

  //----------------------------------------------------------------------------
  // Trace CSV: 每个 ctrl 上升沿在活跃区采样(NBA 前的当沿值)。
  // 注意: Icarus 11 下 $fwrite 的格式说明符数量必须与参数数量严格一致，
  // 否则多余参数会串入后续写调用(已用最小复现确认)。全部信号用十进制打印，
  // alive/evt 为 4 位位掩码(bit i 对应源 i)。列含义见 tools/check_wave.py。
  //----------------------------------------------------------------------------
  always @(posedge ctrl_clk) begin
    cycle = cycle + 1;
    if (tfd)
      $fwrite(tfd,
        "%0d,%0.3f,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d\n",
        cycle, $realtime,
        ctrl_rst_n, state_dbg(), cur_sel, pause,
        sw_req, sw_sel, sw_seq, sw_busy, sw_ack, sw_ack_seq,
        sw_result, sw_reason, sw_done, sw_fail,
        src_alive, evt_strobe,
        evt_count_flat[0*TAG_W +: TAG_W], evt_count_flat[1*TAG_W +: TAG_W],
        evt_count_flat[2*TAG_W +: TAG_W], evt_count_flat[3*TAG_W +: TAG_W],
        out_pulse, out_src, out_tag,
        src_clk[0], src_clk[1], src_clk[2], src_clk[3]);
  end

  // 取 FSM 状态用于 trace(通过层级引用 DUT 内部状态)
  function [1:0] state_dbg;
    begin
      state_dbg = dut.state;
    end
  endfunction

  //----------------------------------------------------------------------------
  // 任务
  //----------------------------------------------------------------------------
  task automatic report_error;
    input string msg;
    begin
      errors = errors + 1;
      $display("TB_ERROR t=%0.3f ns: %s", $realtime, msg);
    end
  endtask

  task automatic chk;
    input         cond;
    input string  msg;
    begin
      checks = checks + 1;
      if (cond !== 1'b1)
        report_error(msg);
    end
  endtask

  task automatic mark;
    input string msg;
    begin
      if (mfd) $fwrite(mfd, "%0.3f,%s\n", $realtime, msg);
      $display("MARK  t=%0.3f ns  %s", $realtime, msg);
    end
  endtask

  task automatic send_req;
    input [1:0] sel;
    input [3:0] seq;
    begin
      @(posedge ctrl_clk);
      sw_req <= 1'b1;
      sw_sel <= sel;
      sw_seq <= seq;
      @(posedge ctrl_clk);
      sw_req <= 1'b0;
    end
  endtask

  // 激励在 ctrl 下降沿阻塞驱动 pause，保证下一个上升沿(DUT 决策沿)采样到
  // 稳定值；避免“沿上 NBA 改 pause 与 DUT 同沿采样旧值”造成的对齐假错误。
  task automatic set_pause;
    input p;
    begin
      @(negedge ctrl_clk);
      pause = p;
    end
  endtask

  // 等待一个 ctrl 上升沿后的 NBA 稳定点(用于对齐快照/采样)
  task automatic align_posedge;
    begin
      @(posedge ctrl_clk);
      #1;
    end
  endtask

  task automatic stop_src;
    input integer id;
    begin
      case (id)
        0: src_run[0] = 1'b0;
        1: src_run[1] = 1'b0;
        2: src_run[2] = 1'b0;
        3: src_run[3] = 1'b0;
      endcase
      mark($sformatf("STOP_SRC %0d (generator exit after current half-cycle)", id));
    end
  endtask

  task automatic wait_ack;
    output [3:0] got_seq;
    output [1:0] got_res;
    output [1:0] got_reason;
    output       got_done;
    output       got_fail;
    integer to;
    begin
      got_seq = 4'bxxxx; got_res = 2'bxx; got_reason = 2'bxx;
      got_done = 1'bx; got_fail = 1'bx;
      to = 0;
      while (sw_ack !== 1'b1 && to < 6000) begin
        @(posedge ctrl_clk);
        #1;
        to = to + 1;
      end
      if (sw_ack === 1'b1) begin
        got_seq    = sw_ack_seq;
        got_res    = sw_result;
        got_reason = sw_reason;
        got_done   = sw_done;
        got_fail   = sw_fail;
      end else begin
        report_error("wait_ack timeout (no terminal ack)");
      end
    end
  endtask

  task automatic wait_alive;
    input  integer id;
    input  integer maxc;
    output        ok;
    integer c;
    begin
      ok = 1'b0; c = 0;
      while (src_alive[id] !== 1'b1 && c < maxc) begin
        @(posedge ctrl_clk); #1; c = c + 1;
      end
      ok = (src_alive[id] === 1'b1);
    end
  endtask

  task automatic wait_dead;
    input  integer id;
    input  integer maxc;
    output        ok;
    integer c;
    begin
      ok = 1'b0; c = 0;
      while (src_alive[id] !== 1'b0 && c < maxc) begin
        @(posedge ctrl_clk); #1; c = c + 1;
      end
      ok = (src_alive[id] === 1'b0);
    end
  endtask

  //----------------------------------------------------------------------------
  // 主激励: 定向场景序列
  //----------------------------------------------------------------------------
  reg [3:0] aseq;
  reg [1:0] ares, areason;
  reg       adone, afail;
  reg       ok;
  integer   beat_s0_at_e_req;
  integer   beat_s0_at_e_ack;
  integer   beat_s0_after;
  integer   beat_s0_f_begin;
  integer   beat_s0_f_end;
  integer   beat_s1_g;

  initial begin : stimulus
    // 文件与波形
    tfd = $fopen($sformatf("waves/trace_phase%0d.csv", phase_mode), "w");
    efd = $fopen($sformatf("waves/src_edges_phase%0d.csv", phase_mode), "w");
    mfd = $fopen($sformatf("waves/markers_phase%0d.csv", phase_mode), "w");
    $fwrite(tfd, "cycle,t_ns,rst_n,state,cur_sel,pause,req,sel,seq,busy,ack,ack_seq,result,reason,done,fail,alive,evt,cnt0,cnt1,cnt2,cnt3,opulse,osrc,otag,s0,s1,s2,s3\n");
    $fwrite(efd, "time_ns,id,edge\n");
    $fwrite(mfd, "time_ns,msg\n");
    $dumpfile($sformatf("waves/tb_phase%0d.vcd", phase_mode));
    $dumpvars(0, tb_clk_source_switch);

    // 初始状态
    ctrl_rst_n = 1'b0;
    sw_req     = 1'b0;
    sw_sel     = 2'd0;
    sw_seq     = 4'd0;
    pause      = 1'b0;
    e_pending_mon = 1'b0;

    mark($sformatf("SIM_START phase_mode=%0d ctrl=5ns periods=[20/15/13/18] variants", phase_mode));

    // 复位保持 120ns, 让四路源先产生沿
    #120.0;
    ctrl_rst_n = 1'b1;
    mark("RESET_RELEASE");

    // 等待四路源全部被存活监视器确认
    wait_alive(0, 2000, ok); chk(ok, "S0 alive after reset");
    wait_alive(1, 2000, ok); chk(ok, "S1 alive after reset");
    wait_alive(2, 2000, ok); chk(ok, "S2 alive after reset");
    wait_alive(3, 2000, ok); chk(ok, "S3 alive after reset");
    #200.0;
    chk(cur_sel === 2'd0, "default cur_sel is old source 0");
    chk(out_beats[0] >= 4, $sformatf("baseline S0 streaming beats=%0d", out_beats[0]));
    mark($sformatf("BRINGUP_DONE s0_beats=%0d edges0=%0d", out_beats[0], src_edges[0]));

    //--------------------------------------------------------------------------
    // Phase A: 旧源 S0 基线输出
    //--------------------------------------------------------------------------
    mark("PHASE_A_S0_BASE_BEGIN");
    #400.0;
    chk(cur_sel === 2'd0, "A: still on S0");
    chk(out_beats[0] >= 12, $sformatf("A: S0 complete pulses forwarded=%0d", out_beats[0]));
    mark($sformatf("PHASE_A_S0_BASE_END beats0=%0d", out_beats[0]));

    //--------------------------------------------------------------------------
    // Phase B: S0 -> S1 成功切换(不同周期/相位)
    //--------------------------------------------------------------------------
    mark("PHASE_B_SW_TO_S1_REQ");
    send_req(2'd1, 4'd1);
    wait_ack(aseq, ares, areason, adone, afail);
    chk(aseq === 4'd1, "B: ack seq=1 echoed");
    chk(ares === 2'd1, "B: result OK");
    chk(adone === 1'b1 && afail === 1'b0, "B: sw_done pulse high / sw_fail low at ack");
    chk(cur_sel === 2'd1, "B: cur_sel committed to S1");
    mark($sformatf("PHASE_B_SW_TO_S1_ACK res=%0d", ares));
    #300.0;
    chk(out_beats[1] >= 12, $sformatf("B: S1 pulses after switch=%0d", out_beats[1]));

    // Phase C: S1 -> S3
    mark("PHASE_C_SW_TO_S3_REQ");
    send_req(2'd3, 4'd2);
    wait_ack(aseq, ares, areason, adone, afail);
    chk(aseq === 4'd2 && ares === 2'd1 && cur_sel === 2'd3, "C: switch to S3 OK");
    mark("PHASE_C_SW_TO_S3_ACK");
    #250.0;
    chk(out_beats[3] >= 10, $sformatf("C: S3 pulses=%0d", out_beats[3]));

    // Phase D: S3 -> S2
    mark("PHASE_D_SW_TO_S2_REQ");
    send_req(2'd2, 4'd3);
    wait_ack(aseq, ares, areason, adone, afail);
    chk(aseq === 4'd3 && ares === 2'd1 && cur_sel === 2'd2, "D: switch to S2 OK");
    mark("PHASE_D_SW_TO_S2_ACK");
    #200.0;
    chk(out_beats[2] >= 8, $sformatf("D: S2 pulses=%0d", out_beats[2]));

    // 回到旧源 S0
    mark("PHASE_D2_BACK_TO_S0_REQ");
    send_req(2'd0, 4'd4);
    wait_ack(aseq, ares, areason, adone, afail);
    chk(aseq === 4'd4 && ares === 2'd1 && cur_sel === 2'd0, "D2: back to S0 OK");
    mark("PHASE_D2_BACK_TO_S0_ACK");
    #200.0;

    //--------------------------------------------------------------------------
    // Phase E(核心条款): 新来源 S2 停止后再发切换请求。
    //   切换必须给出可识别的未完成结果(INCOMPLETE/DEAD)；旧源 S0 尚活，
    //   从停源前到失败应答后再观察 300ns，S0 输出持续、cur_sel 始终为 0，
    //   绝不丢掉整个输出。先停源并等存活监视器确认死亡再请求，消除 CDC 竞态。
    //--------------------------------------------------------------------------
    beat_s0_at_e_req = out_beats[0];   // E 窗口起点(停源前)
    mark("PHASE_E_STOP_NEW_SRC_S2");
    stop_src(2);
    wait_dead(2, 2000, ok);
    chk(ok, "E: S2 liveness monitor reports dead");
    #60.0;                              // 排空同步链中可能残留的最后事件
    chk(src_alive[2] === 1'b0, "E: src_alive[S2] low before request");

    e_pending_mon = 1'b1;
    mark("PHASE_E_REQ_TO_DEAD_S2 seq=10");
    send_req(2'd2, 4'd10);
    wait_ack(aseq, ares, areason, adone, afail);
    e_pending_mon = 1'b0;
    beat_s0_at_e_ack = out_beats[0];

    chk(aseq === 4'd10, "E: incomplete ack echoes seq=10 (not a stale seq)");
    chk(ares === 2'd2, $sformatf("E: identifiable INCOMPLETE result code, got %0d", ares));
    chk(afail === 1'b1 && adone === 1'b0, "E: sw_fail pulse high / sw_done low at ack");
    chk(areason === 2'd1, $sformatf("E: reason=DEAD, got %0d", areason));
    chk(cur_sel === 2'd0, "E: cur_sel remains OLD source S0 after failure");
    chk(sw_busy === 1'b0, "E: busy deasserted after incomplete termination");
    mark($sformatf("PHASE_E_INCOMPLETE_ACK seq=%0d res=%0d reason=%0d s0_beats=%0d",
                   aseq, ares, areason, beat_s0_at_e_ack));

    // 失败后继续观察: 旧源 S0 的完整脉冲流没有被打断
    beat_s0_after = out_beats[0];
    #300.0;
    chk((out_beats[0] - beat_s0_after) >= 10,
        $sformatf("E: S0 continues after incomplete result, +%0d beats",
                  out_beats[0] - beat_s0_after));
    chk((out_beats[0] - beat_s0_at_e_req) >= 18,
        $sformatf("E: whole-window old-S0 output preserved, +%0d beats",
                  out_beats[0] - beat_s0_at_e_req));
    mark($sformatf("PHASE_E_CONTINUE_END s0_total=%0d window_delta=%0d",
                   out_beats[0], out_beats[0] - beat_s0_at_e_req));

    //--------------------------------------------------------------------------
    // Phase F(核心条款): 暂停 -> 恢复 -> 重选旧源 S0；
    //   残留确认不得多产生一拍。记分板逐周期比对 + 标签唯一 + 计数核对。
    //--------------------------------------------------------------------------
    mark("PHASE_F_PAUSE_ON");
    set_pause(1'b1);            // 下一个 ctrl 下降沿阻塞置位
    align_posedge;              // 首个按 pause=1 决策的上升沿已完成
    beat_s0_f_begin = out_beats[0]; // 该沿之前的在途拍均已被 negedge 记分
    #160.0;  // 暂停窗口内 S0 仍有完整周期，但消费者不应收到任何拍
    chk(out_beats[0] === beat_s0_f_begin, "F: pause gated every output beat");
    align_posedge;
    chk(out_pulse === 1'b0, "F: no pulse at aligned sample while paused");
    mark("PHASE_F_PAUSE_OFF");
    set_pause(1'b0);
    align_posedge;              // 恢复后首个决策沿完成，取冻结基线
    beat_s0_f_begin = out_beats[0];
    mark("PHASE_F_RESELECT_OLD_S0_REQ seq=11 (stale ack from seq=10 must not add a beat)");
    send_req(2'd0, 4'd11);
    wait_ack(aseq, ares, areason, adone, afail);
    chk(aseq === 4'd11, "F: reselect ack uses fresh seq=11");
    chk(ares === 2'd1 && cur_sel === 2'd0, "F: reselect old S0 completes OK");
    #400.0;
    beat_s0_f_end = out_beats[0];
    chk((beat_s0_f_end - beat_s0_f_begin) >= 14,
        $sformatf("F: S0 beats after resume/reselect=%0d (expect ~20)",
                  beat_s0_f_end - beat_s0_f_begin));
    // 关键反残留断言: 该窗口实际拍数必须等于 S0 在窗口内被 DUT 观测到的事件数
    // (由 Python 独立重算 trace 做精确相等; 这里给运行时下界与标签唯一性兜底)
    mark($sformatf("PHASE_F_END s0_delta=%0d tag_dups_checked_by_monitor",
                   beat_s0_f_end - beat_s0_f_begin));
    #200.0;

    //--------------------------------------------------------------------------
    // Phase G: 选中源 S1 停振 -> 输出自然停止且无残脉冲；改切活源 S0 -> 恢复
    //--------------------------------------------------------------------------
    mark("PHASE_G_SW_TO_S1_REQ seq=12");
    send_req(2'd1, 4'd12);
    wait_ack(aseq, ares, areason, adone, afail);
    chk(aseq === 4'd12 && ares === 2'd1 && cur_sel === 2'd1, "G: switch to S1 OK");
    #120.0;
    stop_src(1);
    wait_dead(1, 2000, ok);
    chk(ok, "G: S1 liveness monitor reports dead after stop");
    #80.0;  // 排空最后一个已完成周期在同步/转发链中的残余节拍
    beat_s1_g = out_beats[1];   // 管线排空后再快照
    #300.0;
    chk(out_beats[1] === beat_s1_g, "G: dead selected source produces no extra/partial beat");
    chk(out_pulse === 1'b0, "G: output idle after selected source stops");
    mark("PHASE_G_SW_BACK_TO_S0_REQ seq=13");
    send_req(2'd0, 4'd13);
    wait_ack(aseq, ares, areason, adone, afail);
    chk(aseq === 4'd13 && ares === 2'd1 && cur_sel === 2'd0, "G: recovery switch to S0 OK");
    beat_s0_f_begin = out_beats[0];
    #300.0;
    chk((out_beats[0] - beat_s0_f_begin) >= 10, "G: output stream resumes on alive S0");
    mark($sformatf("PHASE_G_END total_beats s0=%0d s1=%0d s2=%0d s3=%0d",
                   out_beats[0], out_beats[1], out_beats[2], out_beats[3]));

    //--------------------------------------------------------------------------
    // 应答历史精确核对: 顺序/序号/结果必须与场景完全一致(无重复残留应答)
    //--------------------------------------------------------------------------
    chk(ack_n === 8, $sformatf("ack history length=8, got %0d", ack_n));
    if (ack_n === 8) begin
      chk(ack_seq_log[0]===4'd1  && ack_res_log[0]===2'd1, "ack[0] seq1 OK");
      chk(ack_seq_log[1]===4'd2  && ack_res_log[1]===2'd1, "ack[1] seq2 OK");
      chk(ack_seq_log[2]===4'd3  && ack_res_log[2]===2'd1, "ack[2] seq3 OK");
      chk(ack_seq_log[3]===4'd4  && ack_res_log[3]===2'd1, "ack[3] seq4 OK");
      chk(ack_seq_log[4]===4'd10 && ack_res_log[4]===2'd2, "ack[4] seq10 INCOMPLETE");
      chk(ack_seq_log[5]===4'd11 && ack_res_log[5]===2'd1, "ack[5] seq11 OK (fresh, no replay of seq10)");
      chk(ack_seq_log[6]===4'd12 && ack_res_log[6]===2'd1, "ack[6] seq12 OK");
      chk(ack_seq_log[7]===4'd13 && ack_res_log[7]===2'd1, "ack[7] seq13 OK");
    end

    #100.0;
    $fclose(tfd); $fclose(efd); $fclose(mfd);
    tfd = 0; efd = 0; mfd = 0;
    $display("TB_SUMMARY phase_mode=%0d errors=%0d checks=%0d acks=%0d beats=[s0=%0d,s1=%0d,s2=%0d,s3=%0d] edges=[%0d,%0d,%0d,%0d]",
             phase_mode, errors, checks, ack_n,
             out_beats[0], out_beats[1], out_beats[2], out_beats[3],
             src_edges[0], src_edges[1], src_edges[2], src_edges[3]);
    if (errors == 0)
      $display("SIM_RESULT PASS phase_mode=%0d checks=%0d", phase_mode, checks);
    else
      $display("SIM_RESULT FAIL phase_mode=%0d errors=%0d checks=%0d", phase_mode, errors, checks);
    $finish;
  end

  // 全局看门狗
  initial begin
    #(60000.0);
    $display("TB_ERROR: watchdog timeout (stimulus hung)");
    $display("SIM_RESULT FAIL phase_mode=%0d errors=999", phase_mode);
    $finish;
  end

endmodule
