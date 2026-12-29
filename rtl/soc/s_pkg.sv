// Types of the SoC around the cores.
package s_pkg;
  localparam int unsigned ADDR_W = 40;

  typedef struct packed {
    logic              we;
    logic              atomic;  // with we: AMO or SC, on 4 or 8 bytes
    logic [4:0]        funct5;
    logic              track;   // a read for a cache that wants probes
    logic [ADDR_W-1:3] addr;
    logic [63:0]       wdata;
    logic [7:0]        wstrb;
  } req_t;
endpackage
