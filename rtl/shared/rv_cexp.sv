// Turns a 16-bit instruction of the C extension into the 32-bit one that does
// the same. Reserved encodings set `illegal`. EXT_D adds the loads and stores
// of double-precision registers.
module rv_cexp #(
    parameter bit EXT_D = 1'b0
) (
    input  logic [15:0] c,
    output logic [31:0] instr,
    output logic        illegal
);
  localparam logic [6:0] LOAD = 7'h03, LOAD_FP = 7'h07, OP_IMM = 7'h13, OP_IMM_32 = 7'h1b;
  localparam logic [6:0] STORE = 7'h23, STORE_FP = 7'h27, OP = 7'h33, LUI = 7'h37, OP_32 = 7'h3b;
  localparam logic [6:0] BRANCH = 7'h63, JALR = 7'h67, JAL = 7'h6f;

  logic [4:0] rd, rs2, rdp, rsp;  // full register numbers, and x8 to x15
  assign rd  = c[11:7];
  assign rs2 = c[6:2];
  assign rsp = {2'b01, c[9:7]};
  assign rdp = {2'b01, c[4:2]};

  // Immediates, each named after its first user
  logic [11:0] imm_ci, imm_4spn, imm_lw, imm_ld, imm_lwsp, imm_ldsp, imm_swsp, imm_sdsp, imm_16sp;
  logic [20:1] imm_j;
  logic [12:1] imm_b;
  assign imm_ci   = {{7{c[12]}}, c[6:2]};
  assign imm_4spn = {2'b0, c[10:7], c[12:11], c[5], c[6], 2'b0};
  assign imm_lw   = {5'b0, c[5], c[12:10], c[6], 2'b0};
  assign imm_ld   = {4'b0, c[6:5], c[12:10], 3'b0};
  assign imm_lwsp = {4'b0, c[3:2], c[12], c[6:4], 2'b0};
  assign imm_ldsp = {3'b0, c[4:2], c[12], c[6:5], 3'b0};
  assign imm_swsp = {4'b0, c[8:7], c[12:9], 2'b0};
  assign imm_sdsp = {3'b0, c[9:7], c[12:10], 3'b0};
  assign imm_16sp = {{3{c[12]}}, c[4:3], c[5], c[2], c[6], 4'b0};
  assign imm_j    = {{10{c[12]}}, c[8], c[10:9], c[6], c[7], c[2], c[11], c[5:3]};
  assign imm_b    = {{5{c[12]}}, c[6:5], c[2], c[11:10], c[4:3]};

  function automatic logic [31:0] i_type(input logic [11:0] imm, input logic [4:0] rs1,
                                         input logic [2:0] f3, input logic [4:0] d,
                                         input logic [6:0] op);
    return {imm, rs1, f3, d, op};
  endfunction
  function automatic logic [31:0] s_type(input logic [11:0] imm, input logic [4:0] r2,
                                         input logic [4:0] rs1, input logic [2:0] f3,
                                         input logic [6:0] op);
    return {imm[11:5], r2, rs1, f3, imm[4:0], op};
  endfunction

  always_comb begin
    illegal = 1'b0;
    instr   = '0;
    case ({c[1:0], c[15:13]})
      5'b00_000: begin  // C.ADDI4SPN; also the all-zero word
        instr   = i_type(imm_4spn, 5'd2, 3'd0, rdp, OP_IMM);
        illegal = c[12:5] == '0;
      end
      5'b00_001: begin
        instr   = i_type(imm_ld, rsp, 3'd3, rdp, LOAD_FP);
        illegal = !EXT_D;
      end
      5'b00_010: instr = i_type(imm_lw, rsp, 3'd2, rdp, LOAD);
      5'b00_011: instr = i_type(imm_ld, rsp, 3'd3, rdp, LOAD);
      5'b00_101: begin
        instr   = s_type(imm_ld, rdp, rsp, 3'd3, STORE_FP);
        illegal = !EXT_D;
      end
      5'b00_110: instr = s_type(imm_lw, rdp, rsp, 3'd2, STORE);
      5'b00_111: instr = s_type(imm_ld, rdp, rsp, 3'd3, STORE);

      5'b01_000: instr = i_type(imm_ci, rd, 3'd0, rd, OP_IMM);
      5'b01_001: begin
        instr   = i_type(imm_ci, rd, 3'd0, rd, OP_IMM_32);
        illegal = rd == 5'd0;
      end
      5'b01_010: instr = i_type(imm_ci, 5'd0, 3'd0, rd, OP_IMM);
      5'b01_011: begin
        if (rd == 5'd2) instr = i_type(imm_16sp, 5'd2, 3'd0, 5'd2, OP_IMM);
        else instr = {{15{c[12]}}, c[6:2], rd, LUI};
        illegal = {c[12], c[6:2]} == '0;
      end
      5'b01_100: begin
        case (c[11:10])
          2'd0: instr = i_type({6'b000000, c[12], c[6:2]}, rsp, 3'd5, rsp, OP_IMM);
          2'd1: instr = i_type({6'b010000, c[12], c[6:2]}, rsp, 3'd5, rsp, OP_IMM);
          2'd2: instr = i_type(imm_ci, rsp, 3'd7, rsp, OP_IMM);
          default: begin
            case ({c[12], c[6:5]})
              3'd0:    instr = {7'h20, rdp, rsp, 3'd0, rsp, OP};     // SUB
              3'd1:    instr = {7'h00, rdp, rsp, 3'd4, rsp, OP};     // XOR
              3'd2:    instr = {7'h00, rdp, rsp, 3'd6, rsp, OP};     // OR
              3'd3:    instr = {7'h00, rdp, rsp, 3'd7, rsp, OP};     // AND
              3'd4:    instr = {7'h20, rdp, rsp, 3'd0, rsp, OP_32};  // SUBW
              3'd5:    instr = {7'h00, rdp, rsp, 3'd0, rsp, OP_32};  // ADDW
              default: illegal = 1'b1;
            endcase
          end
        endcase
      end
      5'b01_101: instr = {imm_j[20], imm_j[10:1], imm_j[11], imm_j[19:12], 5'd0, JAL};
      5'b01_110, 5'b01_111:
      instr = {imm_b[12], imm_b[10:5], 5'd0, rsp, 2'b00, c[13], imm_b[4:1], imm_b[11], BRANCH};

      5'b10_000: instr = i_type({6'b000000, c[12], c[6:2]}, rd, 3'd1, rd, OP_IMM);
      5'b10_001: begin
        instr   = i_type(imm_ldsp, 5'd2, 3'd3, rd, LOAD_FP);
        illegal = !EXT_D;
      end
      5'b10_010: begin
        instr   = i_type(imm_lwsp, 5'd2, 3'd2, rd, LOAD);
        illegal = rd == 5'd0;
      end
      5'b10_011: begin
        instr   = i_type(imm_ldsp, 5'd2, 3'd3, rd, LOAD);
        illegal = rd == 5'd0;
      end
      5'b10_100: begin
        if (rs2 != 5'd0) instr = {7'h00, rs2, c[12] ? rd : 5'd0, 3'd0, rd, OP};  // C.ADD, C.MV
        else if (rd != 5'd0) instr = i_type('0, rd, 3'd0, {4'b0, c[12]}, JALR);
        else begin
          instr   = 32'h0010_0073;  // C.EBREAK
          illegal = !c[12];
        end
      end
      5'b10_101: begin
        instr   = s_type(imm_sdsp, rs2, 5'd2, 3'd3, STORE_FP);
        illegal = !EXT_D;
      end
      5'b10_110: instr = s_type(imm_swsp, rs2, 5'd2, 3'd2, STORE);
      5'b10_111: instr = s_type(imm_sdsp, rs2, 5'd2, 3'd3, STORE);
      default:   illegal = 1'b1;
    endcase
    // An illegal instruction is reported as it was.
    if (illegal) instr = {16'b0, c};
  end
endmodule
