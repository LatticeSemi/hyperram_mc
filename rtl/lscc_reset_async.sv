
//---------------------------------------------------------------------
// Module: lscc_reset_async
//---------------------------------------------------------------------
// Copyright (c) 2024 by Lattice Semiconductor Corporation
//---------------------------------------------------------------------
//
//  Params:
//  + SYNC_STAGE    -   Number of register stages used in synchronizers
//                      Allowable range is from 2 to 4
//  + SIM_ASSERT_EN -   Assertion enable
//
//  Ports:
//  + src_rst_n     -   Source reset (active low)
//
//  + dest_clk      -   Destination clock
//  + dest_rst      -   Destination reset (active high)
//  + dest_rst_n    -   Destination reset (active low)
//
//---------------------------------------------------------------------

`ifndef __LSCC_RESET_ASYNC__
`define __LSCC_RESET_ASYNC__

module lscc_reset_async #(
    parameter SYNC_STAGE    = 2     ,
    parameter SIM_ASSERT_EN = 1'b1
)(
    input  logic    src_rst_n   ,
    input  logic    dest_clk    ,
    output logic    dest_rst    /* synthesis syn_preserve=1 */,
    output logic    dest_rst_n  /* synthesis syn_preserve=1 */
)/* synthesis LATTICE_IP_MODULE=1 */;
    
    logic [SYNC_STAGE-1:0]  rstn_sync/* synthesis syn_preserve=1 */;
    logic [SYNC_STAGE-1:0]  rst_sync/* synthesis syn_preserve=1 */;  
        
    always_ff @ (posedge dest_clk or negedge src_rst_n)
    begin
        if (~src_rst_n) 
        begin
            rstn_sync <= {SYNC_STAGE{1'b0}};
            rst_sync <= {SYNC_STAGE{1'b1}};
        end
        else 
        begin
            rstn_sync <= {rstn_sync[SYNC_STAGE-2:0], 1'b1};
            rst_sync <= {rst_sync[SYNC_STAGE-2:0], 1'b0};
        end
    end
    
    assign dest_rst_n   = rstn_sync[SYNC_STAGE-1];
    assign dest_rst     = rst_sync[SYNC_STAGE-1];

endmodule

`endif
