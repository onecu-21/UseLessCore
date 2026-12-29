// One integer issue queue of the P-core, with the sizes it has there.
module sky_iq
  import p_pkg::*;
(
    input  logic                       clk,
    input  logic                       rst_n,
    input  flush_t                     flush,
    input  rob_id_t                    rob_head,
    input  logic                       port1_booked,
    input  logic                       div_busy,
    output logic                       room,
    output logic [$clog2(IQ_INT+1)-1:0] used,
    input  logic [DW-1:0]              enq_valid,
    input  iq_tag_t [DW-1:0]           enq_tag,
    input  int_op_t [DW-1:0]           enq_payload,
    input  logic [WAKES-1:0]           wake_valid,
    input  preg_t [WAKES-1:0]          wake_preg,
    input  logic [LPORTS-1:0]          cancel,
    input  preg_t [LPORTS-1:0]         cancel_preg,
    output logic [1:0]                 iss_valid,
    output iq_tag_t [1:0]              iss_tag,
    output int_op_t [1:0]              iss_payload
);
  p_iq #(.DEPTH(IQ_INT), .PW($bits(int_op_t)), .PORTS(2)) u_iq (.hold('0), .*);
endmodule
