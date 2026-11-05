//---------------------------------------------------------------------
// Module: lscc_sync
//---------------------------------------------------------------------
// Copyright (c) 2024 by Lattice Semiconductor Corporation
//---------------------------------------------------------------------
//
//  Params:
//  + SYNC_STAGE    -   Number of register stages used in synchronizers
//                      Allowable range is from 2 to 4
//  + DEST_RST_MODE -   Reset mode
//                      (SYNC = Synchronous, ASYNC - Asynchronous)
//  + RST_INIT      -   Default reset value
//  + REGMODE       -   If enabled, there will be additional flop
//                      at the output before sending the output data
//
//  Ports:
//  + in_data       -   Input data in src_clk domain
//
//  + dest_rst_n    -   Destination reset (active low)
//  + dest_clk      -   Destination clock
//  + out_data      -   Output data after sync in dest_clk domain
//
//---------------------------------------------------------------------

`ifndef __LSCC_SYNC__
`define __LSCC_SYNC__

// Uncomment this line if you would like to run simulation with SIM_META_EN 
// manually (for debug purposes)
//`include "../verif/uvm_tb/tb_macro_list.sv"

module lscc_sync #(
    parameter SYNC_STAGE    = 2         ,
    parameter DEST_RST_MODE = "ASYNC"   ,
    parameter RST_INIT      = 1'b0      ,
    parameter REGMODE       = 1'b0
)(
    input  logic    in_data     ,
    input  logic    dest_rst_n  ,
    input  logic    dest_clk    ,
    output logic    out_data
)/* synthesis LATTICE_IP_MODULE=1 */;

    //------------------------------------------------------------------------------
    // CDC
    //------------------------------------------------------------------------------
    logic                   dout_meta;
    logic [SYNC_STAGE-2:0]  dout;

    `ifndef SIM_META_EN            
        
        generate 
          if (SYNC_STAGE==2) begin
            logic dout_cc/* synthesis syn_preserve=1 CDC_Register=2 */;
            
            if (DEST_RST_MODE=="ASYNC") 
            begin
                always_ff @ (posedge dest_clk or negedge dest_rst_n)
                begin
                    if (~dest_rst_n)
                    begin
                        dout_cc <= RST_INIT;
                    end
                    else
                    begin
                        dout_cc <= in_data;
                    end
                end
            end
            else 
            begin
                always_ff @ (posedge dest_clk)
                begin
                    if (~dest_rst_n)
                    begin
                        dout_cc <= RST_INIT;
                    end
                    else
                    begin
                        dout_cc <= in_data;
                    end
                end
            end
            assign dout_meta = dout_cc;
          end
          else if (SYNC_STAGE==3) begin
            logic dout_cc/* synthesis syn_preserve=1 CDC_Register=3 */;
            
            if (DEST_RST_MODE=="ASYNC") 
            begin
                always_ff @ (posedge dest_clk or negedge dest_rst_n)
                begin
                    if (~dest_rst_n)
                    begin
                        dout_cc <= RST_INIT;
                    end
                    else
                    begin
                        dout_cc <= in_data;
                    end
                end
            end
            else 
            begin
                always_ff @ (posedge dest_clk)
                begin
                    if (~dest_rst_n)
                    begin
                        dout_cc <= RST_INIT;
                    end
                    else
                    begin
                        dout_cc <= in_data;
                    end
                end
            end
            assign dout_meta = dout_cc;
          end
          else begin
            logic dout_cc/* synthesis syn_preserve=1 CDC_Register=4 */;
            
            if (DEST_RST_MODE=="ASYNC") 
            begin
                always_ff @ (posedge dest_clk or negedge dest_rst_n)
                begin
                    if (~dest_rst_n)
                    begin
                        dout_cc <= RST_INIT;
                    end
                    else
                    begin
                        dout_cc <= in_data;
                    end
                end
            end
            else 
            begin
                always_ff @ (posedge dest_clk)
                begin
                    if (~dest_rst_n)
                    begin
                        dout_cc <= RST_INIT;
                    end
                    else
                    begin
                        dout_cc <= in_data;
                    end
                end
            end
            assign dout_meta = dout_cc;
          end
        endgenerate
        
        generate
            if (DEST_RST_MODE=="ASYNC") 
            begin
                always_ff @ (posedge dest_clk or negedge dest_rst_n)
                begin
                    if (~dest_rst_n)
                    begin
                        dout <= {(SYNC_STAGE-1){RST_INIT}};
                    end
                    else
                    begin
                        dout <= (SYNC_STAGE>2) ? {dout[SYNC_STAGE-3:0], dout_meta} : dout_meta;
                    end
                end
            end
            else 
            begin
                always_ff @ (posedge dest_clk)
                begin
                    if (~dest_rst_n)
                    begin
                        dout <= {(SYNC_STAGE-1){RST_INIT}};
                    end
                    else
                    begin
                        dout <= (SYNC_STAGE>2) ? {dout[SYNC_STAGE-3:0], dout_meta} : dout_meta;
                    end
                end
            end
        endgenerate
    
        generate
            if (REGMODE)
            begin
                if (DEST_RST_MODE=="ASYNC") 
                begin
                    always_ff @ (posedge dest_clk or negedge dest_rst_n)
                    begin
                        if (~dest_rst_n)
                            out_data <= RST_INIT;
                        else
                            out_data <= dout[SYNC_STAGE-2];
                    end
                end
                else 
                begin
                    always_ff @ (posedge dest_clk)
                    begin
                        if (~dest_rst_n)
                            out_data <= RST_INIT;
                        else
                            out_data <= dout[SYNC_STAGE-2];
                    end
                end
            end
            else
            begin
                assign out_data = dout[SYNC_STAGE-2];
            end
        endgenerate
        
    `else  
        `ifndef META_PROB
            `define META_PROB 256
        `endif
 
        `ifndef MARGIN
            `define MARGIN 600
        `endif
        
        localparam  MAX_META_PROB = 1024;

        reg [31:0]  time_start              ;
        reg [31:0]  time_end                ;
        reg [31:0]  time_diff               ;
        reg [31:0]  time_diff_abs           ;
        logic       is_data_chg             ;
        logic       in_data_force           ;
        logic       in_data_n               ;
        logic       force_invert_sel        ;
        logic       metasim_en              ;
        logic       meta_random_1 = 1'b0    ;
        logic       meta_random_2 = 1'b0    ;
        int         seed_1      = 12        ;
        int         seed_2      = 34        ;
        logic       data_out_0              ;
        logic       data_out_1              ;
        logic       data_out_2              ;
        logic       out_data_lcl            ;
        
        // Capture the setup time.  If it is less than MARGIN, setup violation
        // happens and metasim should be enabled.
        `ifdef MARGIN
            always @(posedge dest_clk) 
            begin
                time_start <= $time;
            end
            
            always @(in_data)
            begin
                time_end <= $time;
            end
            
            assign time_diff = time_end - time_start;
            assign time_diff_abs = time_diff[31]? -time_diff : time_diff;
            assign is_data_chg = time_diff_abs < `MARGIN;
        `else
            assign is_data_chg = 1'b1;
        `endif
        
        // Randomize the probability of metastability modeling when the in_data 
        // (is_data_chg) is changing 
        always @(posedge is_data_chg) 
        begin
            meta_random_1 <= ($dist_uniform(seed_1, 0, 1) == 1)? 1'b1 : 1'b0;
        end
                
        assign force_invert_sel = meta_random_1 & is_data_chg;
        
        assign in_data_n = ~in_data;
        
        // Invert the value to model the case of metastable flop settling to a value 
        // that is not equal to the in_data
        assign in_data_force = (force_invert_sel)? in_data_n : in_data;
        
        if (DEST_RST_MODE=="ASYNC") 
        begin
            always_ff @ (posedge dest_clk or negedge dest_rst_n)
            begin
                if (~dest_rst_n)
                    data_out_0 <= RST_INIT;
                else
                    data_out_0 <= in_data_force;
            end
        end
        else 
        begin
            always_ff @ (posedge dest_clk)
            begin
                if (~dest_rst_n)
                    data_out_0 <= RST_INIT;
                else
                    data_out_0 <= in_data_force;
            end
        end
        
        // Additional flop if SYNC_STAGE is 3 or 4
        generate
            if (SYNC_STAGE == 3 || SYNC_STAGE == 4)
            begin
                if (DEST_RST_MODE=="ASYNC") 
                begin
                    always_ff @ (posedge dest_clk or negedge dest_rst_n)
                    begin
                        if (~dest_rst_n)
                            data_out_1 <= RST_INIT;
                        else
                            data_out_1 <= data_out_0;
                    end
                end
                else 
                begin
                    always_ff @ (posedge dest_clk)
                    begin
                        if (~dest_rst_n)
                            data_out_1 <= RST_INIT;
                        else
                            data_out_1 <= data_out_0;
                    end
                end
            end
            else
            begin
                assign data_out_1 = data_out_0;
            end
        endgenerate
        
        // Additional flop if SYNC_STAGE is 4
        generate
            if (SYNC_STAGE == 4)
            begin
                if (DEST_RST_MODE=="ASYNC") 
                begin
                    always_ff @ (posedge dest_clk or negedge dest_rst_n)
                    begin
                        if (~dest_rst_n)
                            data_out_2 <= RST_INIT;
                        else
                            data_out_2 <= data_out_1;
                    end
                end
                else 
                begin
                    always_ff @ (posedge dest_clk)
                    begin
                        if (~dest_rst_n)
                            data_out_2 <= RST_INIT;
                        else
                            data_out_2 <= data_out_1;
                    end
                end
            end
            
            else
            begin
                assign data_out_2 = data_out_1;
            end
        endgenerate
        
        if (DEST_RST_MODE=="ASYNC") 
        begin
            always_ff @ (posedge dest_clk or negedge dest_rst_n)
            begin
                if (~dest_rst_n)
                    out_data_lcl <= RST_INIT;
                else
                    out_data_lcl <= data_out_2;
            end
        end
        else 
        begin
            always_ff @ (posedge dest_clk)
            begin
                if (~dest_rst_n)
                    out_data_lcl <= RST_INIT;
                else
                    out_data_lcl <= data_out_2;
            end
        end
        
        // Randomize the probability of metastability modeling when the in_data 
        // (is_data_chg) is changing 
        always @(posedge is_data_chg)
        begin
            meta_random_2 <= ($dist_uniform(seed_2, 1, MAX_META_PROB) <= `META_PROB)? 1'b1 : 1'b0;
        end
        
        // If meta_random_2 is 1'b0, it is modelling for N delay.
        // If meta_random_2 is 1'b1, and :
        //    If meta_random_1 is 1'b0, it is modelling for N-1 delay.
        //    If meta_random_1 is 1'b1, it is modelling for N+1 delay.
        // With N = SYNC_STAGE
        assign metasim_en = (meta_random_2)? meta_random_1 : ~meta_random_1;
        
        // This would select whether to enable metastability modelling (N+1 or N-1)
        // or disable metastability modelling (N)
        assign out_data = (metasim_en) ? out_data_lcl : data_out_2;
        
    `endif
endmodule

`endif
