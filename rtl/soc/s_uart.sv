// Serial port with the registers of a 16550A, one byte each at 0 to 7, and FIFOs of
// 16. One bit takes 16 * divisor cycles of the clock.
//
//   0 RBR/THR (DLL)  1 IER (DLM)  2 IIR/FCR  3 LCR  4 MCR  5 LSR  6 MSR  7 SCR
//
// Without FIFOs a byte that nobody has read stays, and the new one is lost.
// Without modem lines: MSR shows CTS, DSR and DCD as ready, or MCR in loopback. DMA
// mode does not exist. Requests are single-cycle; `strb` also names the bytes that a
// read wants, for some reads have an effect.
module s_uart (
    input  logic        clk,
    input  logic        rst_n,

    input  logic        valid,
    input  logic        we,
    input  logic [63:0] wdata,
    input  logic [ 7:0] strb,
    output logic [63:0] rdata,

    input  logic        rx,
    output logic        tx,
    output logic        irq
);
  logic [7:0] rd, wr;
  assign rd = valid && !we ? strb : '0;
  assign wr = valid && we ? strb : '0;

  // ---------------------------------------------------------------- registers
  logic [3:0] ier;
  logic fifo_on;
  logic [1:0] trigger;
  logic [7:0] lcr, scr;
  logic [4:0] mcr;
  logic [15:0] divisor;
  logic dlab, loop;
  assign dlab = lcr[7];
  assign loop = mcr[4];

  // ------------------------------------------------------------------- FIFOs
  // Received bytes come with their errors: {break, framing, parity}.
  logic [7:0] tf[16];
  logic [10:0] rf[16];
  logic [4:0] t_head, t_tail, r_head, r_tail, t_count, r_count;
  logic t_push, t_pop, r_push, r_pop, t_clear, r_clear, r_full;
  logic [10:0] r_new, r_front;
  assign t_count = t_tail - t_head;
  assign r_count = r_tail - r_head;
  assign r_full  = r_count == (fifo_on ? 5'd16 : 5'd1);
  assign r_front = r_count != '0 ? rf[r_head[3:0]] : '0;
  assign t_push  = wr[0] && !dlab && t_count != 5'd16;
  assign r_pop   = rd[0] && !dlab && r_count != '0;
  assign t_clear = wr[2] && (wdata[18] || wdata[16] != fifo_on);
  assign r_clear = wr[2] && (wdata[17] || wdata[16] != fifo_on);

  // --------------------------------------------------------------- bit clock
  logic [15:0] pre;
  logic tick;  // 16 for each bit
  assign tick = pre == '0;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) pre <= '0;
    else if (tick || (wr[0] && dlab) || (wr[1] && dlab)) pre <= divisor == '0 ? '0 : divisor - 1'b1;
    else pre <= pre - 1'b1;
  end

  // ------------------------------------------------------------- transmitter
  // Start bit, 5 to 8 data bits, parity, 1 or 2 stop bits (1.5 for 5 data bits)
  typedef enum logic [2:0] {IDLE, START, DATA, PARITY, STOP} state_e;
  state_e ts, rs;
  logic [7:0] t_sh, r_sh;
  logic [4:0] t_n, stop_n;
  logic [3:0] r_n;
  logic [2:0] t_bit, r_bit, last_bit;
  logic t_par, r_par, line, sdo;
  assign last_bit = 3'd4 + {1'b0, lcr[1:0]};
  assign stop_n   = !lcr[2] ? 5'd15 : lcr[1:0] == '0 ? 5'd23 : 5'd31;
  assign t_pop    = tick && t_count != '0 && (ts == IDLE || (ts == STOP && t_n == stop_n));
  // Parity: odd, even, or always 1 or 0 (stick)
  function automatic logic parity(input logic x);
    return lcr[5] ? !lcr[4] : x ^ !lcr[4];
  endfunction
  always_comb begin
    case (ts)
      START:   line = 1'b0;
      DATA:    line = t_sh[0];
      PARITY:  line = parity(t_par);
      default: line = 1'b1;
    endcase
  end
  assign sdo = line && !lcr[6];  // break
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      ts    <= IDLE;
      t_n   <= '0;
      t_bit <= '0;
      t_par <= 1'b0;
      t_sh  <= '0;
      tx    <= 1'b1;
    end else begin
      tx <= loop || sdo;
      if (tick) begin
        t_n <= t_n + 1'b1;
        case (ts)
          START: if (t_n == 5'd15) begin
            ts  <= DATA;
            t_n <= '0;
          end
          DATA: if (t_n == 5'd15) begin
            t_n   <= '0;
            t_par <= t_par ^ t_sh[0];
            t_sh  <= t_sh >> 1;
            t_bit <= t_bit + 1'b1;
            if (t_bit == last_bit) ts <= lcr[3] ? PARITY : STOP;
          end
          PARITY: if (t_n == 5'd15) begin
            ts  <= STOP;
            t_n <= '0;
          end
          STOP: if (t_n == stop_n) ts <= IDLE;
          default: ;
        endcase
        if (t_pop) begin
          ts    <= START;
          t_n   <= '0;
          t_bit <= '0;
          t_par <= 1'b0;
          t_sh  <= tf[t_head[3:0]];
        end
      end
    end
  end

  // ---------------------------------------------------------------- receiver
  // Samples every bit in its middle. After a break it waits for the line to rise.
  logic [1:0] sync;
  logic si, was_break, r_bad;
  assign si     = loop ? sdo : sync[1];
  assign r_push = tick && rs == STOP && r_n == 4'd15;
  logic r_zero;  // all bits so far were 0
  assign r_new  = {r_zero && !si, !si, r_bad, r_sh >> (3'd7 - last_bit)};
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      sync      <= '1;
      rs        <= IDLE;
      r_n       <= '0;
      r_bit     <= '0;
      r_sh      <= '0;
      r_par     <= 1'b0;
      r_bad     <= 1'b0;
      r_zero    <= 1'b0;
      was_break <= 1'b0;
    end else begin
      sync <= {sync[0], rx};
      if (si) was_break <= 1'b0;
      if (tick) begin
        r_n <= r_n + 1'b1;
        case (rs)
          IDLE: if (!si && !was_break) begin
            rs  <= START;
            r_n <= 4'd1;
          end
          START: if (r_n == 4'd7) begin  // the middle of the start bit
            rs     <= si ? IDLE : DATA;
            r_n    <= '0;
            r_bit  <= '0;
            r_par  <= 1'b0;
            r_bad  <= 1'b0;
            r_zero <= 1'b1;
          end
          DATA: if (r_n == 4'd15) begin
            r_sh   <= {si, r_sh[7:1]};
            r_par  <= r_par ^ si;
            r_zero <= r_zero && !si;
            r_bit  <= r_bit + 1'b1;
            if (r_bit == last_bit) rs <= lcr[3] ? PARITY : STOP;
          end
          PARITY: if (r_n == 4'd15) begin
            r_bad  <= si != parity(r_par);
            r_zero <= r_zero && !si;
            rs     <= STOP;
          end
          STOP: if (r_n == 4'd15) begin
            rs        <= IDLE;
            was_break <= !si;
          end
          default: ;
        endcase
      end
    end
  end

  // --------------------------------------------------------- status, interrupts
  logic overrun, thre_irq, t_empty, t_idle, timeout, err_front, err_any;
  logic [9:0] age;  // ticks since a byte came or went
  logic [4:0] level;
  logic [3:0] iir;
  logic [7:0] lsr;
  logic err_seen;  // the errors of the front byte were read
  always_comb begin
    case (trigger)
      2'd0:    level = 5'd1;
      2'd1:    level = 5'd4;
      2'd2:    level = 5'd8;
      default: level = 5'd14;
    endcase
    if (!fifo_on) level = 5'd1;
    err_any = 1'b0;
    for (int i = 0; i < 16; i++)
      if ({1'b0, 4'(i) - r_head[3:0]} < r_count && rf[i][10:8] != '0) err_any = 1'b1;
  end
  assign t_empty   = t_count == '0;
  assign t_idle    = t_empty && ts == IDLE;
  assign err_front = r_front[10:8] != '0 && !err_seen;
  assign lsr       = {fifo_on && err_any, t_idle, t_empty, err_seen ? 3'b0 : r_front[10:8], overrun, r_count != '0};
  // 4 characters of up to 12 bits, 16 ticks each
  assign timeout   = fifo_on && r_count != '0 && age == 10'd767;
  always_comb begin
    iir = 4'b0001;
    if (ier[2] && (overrun || err_front)) iir = 4'b0110;
    else if (ier[0] && r_count >= level) iir = 4'b0100;
    else if (ier[0] && timeout) iir = 4'b1100;
    else if (ier[1] && thre_irq) iir = 4'b0010;
  end
  assign irq   = !iir[0];
  assign rdata = {scr, loop ? {mcr[3], mcr[2], mcr[0], mcr[1]} : 4'b1011, 4'b0, lsr, 3'b0, mcr, lcr,
                  fifo_on, fifo_on, 2'b0, iir, dlab ? divisor[15:8] : {4'b0, ier}, dlab ? divisor[7:0] : r_front[7:0]};

  always_ff @(posedge clk) begin
    if (t_push) tf[t_tail[3:0]] <= wdata[7:0];
    if (r_push && !r_full) rf[r_tail[3:0]] <= r_new;
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      ier      <= '0;
      fifo_on  <= 1'b0;
      trigger  <= '0;
      lcr      <= '0;
      mcr      <= '0;
      scr      <= '0;
      divisor  <= 16'd1;
      t_head   <= '0;
      t_tail   <= '0;
      r_head   <= '0;
      r_tail   <= '0;
      overrun  <= 1'b0;
      thre_irq <= 1'b0;
      err_seen <= 1'b0;
      age      <= '0;
    end else begin
      if (wr[0] && dlab) divisor[7:0] <= wdata[7:0];
      if (wr[1] && dlab) divisor[15:8] <= wdata[15:8];
      if (wr[1] && !dlab) ier <= wdata[11:8];
      if (wr[2]) begin
        fifo_on <= wdata[16];
        if (wdata[16]) trigger <= wdata[23:22];
      end
      if (wr[3]) lcr <= wdata[31:24];
      if (wr[4]) mcr <= wdata[36:32];
      if (wr[7]) scr <= wdata[63:56];

      t_tail <= t_clear ? '0 : t_tail + 5'(t_push);
      t_head <= t_clear ? '0 : t_head + 5'(t_pop);
      r_tail <= r_clear ? '0 : r_tail + 5'(r_push && !r_full);
      r_head <= r_clear ? '0 : r_head + 5'(r_pop);
      if (r_push && r_full) overrun <= 1'b1;
      else if (rd[5]) overrun <= 1'b0;
      if (r_pop || r_clear) err_seen <= 1'b0;
      else if (rd[5] && r_count != '0) err_seen <= 1'b1;

      // The transmitter interrupt comes when the FIFO gets empty, or when it is switched
      // on while it is empty; reading IIR or writing a byte ends it.
      if ((t_pop && t_count == 5'd1 && !t_push) || (wr[1] && !dlab && wdata[9] && !ier[1] && t_empty)) thre_irq <= 1'b1;
      else if (t_push || (rd[2] && iir == 4'b0010)) thre_irq <= 1'b0;

      if (r_push || r_pop || r_count == '0) age <= '0;
      else if (tick && age != 10'd767) age <= age + 1'b1;
    end
  end

  logic unused;
  assign unused = &{1'b0, wdata, rd, wr};
endmodule
