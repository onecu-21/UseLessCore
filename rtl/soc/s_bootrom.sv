// Boot ROM. Made by tools/bootrom.py from bootrom.S; do not edit.
module s_bootrom #(
    parameter logic [15:0] UART_DIV = 16'd1
) (
    input  logic [7:3]  addr,
    output logic [63:0] data
);
  always_comb begin
    case (addr)
      5'd0: data = 64'h06051263f1402573;
      5'd1: data = 64'h0000029710000437;
      5'd2: data = 64'h0f82b303ff428293;
      5'd3: data = 64'h007401a308300393;
      5'd4: data = 64'h0083531300640023;
      5'd5: data = 64'h00300393006400a3;
      5'd6: data = 64'h00700393007401a3;
      5'd7: data = 64'h0000031700740123;
      5'd8: data = 64'h0000039703c33303;
      5'd9: data = 64'h0003086303c3b383;
      5'd10: data = 64'h0083531300640023;
      5'd11: data = 64'h00038313ff5ff06f;
      5'd12: data = 64'hfe0314e300000393;
      5'd13: data = 64'h0010029300000593;
      5'd14: data = 64'h0002806701f29293;
      5'd15: data = 64'h6e654820342d3153;
      5'd16: data = 64'h00000a0d7369736f;
      5'd31: data = 64'(UART_DIV);
      default: data = '0;
    endcase
  end
endmodule
