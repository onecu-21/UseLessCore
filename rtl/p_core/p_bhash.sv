// Index and tag of a block in one of the tagged tables. The history is folded
// to the width that is needed.
module p_bhash
  import p_pkg::*;
#(
    parameter int unsigned TABLE = 0
) (
    input  logic [63:BLK]                 block,
    input  ghr_t                          ghr,
    output logic [$clog2(TAGE_DEPTH)-1:0] idx,
    output logic [TAGE_TAG-1:0]           tag
);
  localparam int unsigned IdxW = $clog2(TAGE_DEPTH);
  localparam int unsigned Len = TABLE == 0 ? 5 : TABLE == 1 ? 14 : GHR_W;
  always_comb begin
    idx = block[BLK+:IdxW] ^ block[BLK+IdxW+:IdxW];
    tag = block[BLK+2+TABLE+:TAGE_TAG] ^ {block[BLK+:TAGE_TAG-2], 2'b00};
    for (int unsigned j = 0; j < Len; j++) begin
      idx[j%IdxW]             = idx[j%IdxW] ^ ghr[j];
      tag[j%TAGE_TAG]         = tag[j%TAGE_TAG] ^ ghr[j];
      tag[1+j%(TAGE_TAG - 1)] = tag[1+j%(TAGE_TAG-1)] ^ ghr[j];
    end
  end

  logic unused;
  assign unused = &{1'b0, block, ghr};
endmodule
