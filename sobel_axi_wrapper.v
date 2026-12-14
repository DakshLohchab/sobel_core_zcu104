`timescale 1ns / 1ps

module sobel_axi_wrapper #(
    parameter integer threshold    = 80,
    parameter integer IMAGE_WIDTH  = 128,
    parameter integer IMAGE_HEIGHT = 128
)(
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 aclk CLK" *)
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_axis:m_axis, ASSOCIATED_RESET aresetn" *)
    input  wire       aclk,

    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 aresetn RST" *)
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
    input  wire       aresetn,

    input  wire       s_axis_tvalid,
    input  wire       s_axis_tlast,
    input  wire       m_axis_tready,
    input  wire [7:0] s_axis_tdata,
    output wire       s_axis_tready,
    output wire       m_axis_tvalid,
    output wire       m_axis_tlast,
    output reg  [7:0] m_axis_tdata,
    // Latched on a bad packet until reset or the first beat of a new packet.
    output reg        frame_error
);

    localparam integer NUM_PIXELS = IMAGE_WIDTH * IMAGE_HEIGHT; // 16384
    localparam integer FLUSH_LEN  = IMAGE_WIDTH + 1;            // 129

    localparam integer LAST_PIXEL = NUM_PIXELS - 1;
    localparam integer LAST_FLUSH = FLUSH_LEN - 1;

    localparam [2:0] S_RESET   = 3'd0,
                     S_STREAM  = 3'd1,
                     S_FLUSH   = 3'd2,
                     S_DRAIN   = 3'd3,
                     S_SEND    = 3'd4,
                     S_DISCARD = 3'd5;

    reg [2:0]  state;
    reg [13:0] in_idx, write_idx, read_idx;
    reg [7:0]  flush_cnt;
    reg        core_reset_n;
    reg        data_valid;

    wire       core_out_valid;
    wire [7:0] core_out_data;
    assign s_axis_tready = (state == S_STREAM) || (state == S_DISCARD);
    wire input_fire = s_axis_tvalid && s_axis_tready;
    wire core_in_valid = (state == S_STREAM && input_fire) || state == S_FLUSH;
    wire [7:0] core_in_data = (state == S_STREAM) ? s_axis_tdata : 8'd0;

    // Store and forward one 128x128 frame. A bad input packet can be
    // discarded before any part of its result is exposed to the DMA.
    // No RAM reset is needed: every address is rewritten before S_SEND.
    reg [7:0] frame [0:NUM_PIXELS-1];
    wire capture = core_out_valid &&
                   (state == S_STREAM || state == S_FLUSH || state == S_DRAIN);
    assign m_axis_tvalid = data_valid;
    assign m_axis_tlast = data_valid && (read_idx == LAST_PIXEL[13:0]);
    wire output_fire = m_axis_tvalid && m_axis_tready;
    // Synchronous RAM read. Prefetch pixel zero, then advance only when
    // the current pixel transfers. A stall holds data, valid and last.
    always @(posedge aclk) begin
        if (capture)
            frame[write_idx] <= core_out_data;
        else if (state == S_SEND && (!data_valid || (output_fire && !m_axis_tlast)))
            m_axis_tdata <= frame[data_valid ? read_idx + 14'd1 : 14'd0];
    end

    always @(posedge aclk or negedge aresetn) begin
        if (!aresetn) begin
            state        <= S_RESET;
            in_idx       <= 0;
            write_idx    <= 0;
            read_idx     <= 0;
            flush_cnt    <= 0;
            core_reset_n <= 1'b0;
            data_valid   <= 1'b0;
            frame_error  <= 1'b0;
        end else begin
            if (capture)
                write_idx <= write_idx + 1'b1;

            case (state)
                S_RESET: begin
                    in_idx       <= 0;
                    write_idx    <= 0;
                    read_idx     <= 0;
                    flush_cnt    <= 0;
                    core_reset_n <= 1'b1;
                    state        <= S_STREAM;
                end

                S_STREAM: if (input_fire) begin
                    if (s_axis_tlast != (in_idx == LAST_PIXEL[13:0])) begin
                        frame_error  <= 1'b1;
                        core_reset_n <= 1'b0;
                        // Early TLAST already delimits the bad packet.
                        // For missing TLAST, consume through the next
                        // accepted TLAST (or use aresetn to resynchronize).
                        state <= s_axis_tlast ? S_RESET : S_DISCARD;
                    end else begin
                        frame_error <= 1'b0;
                        if (s_axis_tlast)
                            state <= S_FLUSH;
                        else
                            in_idx <= in_idx + 1'b1;
                    end
                end

                S_DISCARD: if (input_fire && s_axis_tlast)
                    state <= S_RESET;

                // Advance the window past the right and bottom borders.
                S_FLUSH: begin
                    if (flush_cnt == LAST_FLUSH[7:0])
                        state <= S_DRAIN;
                    else
                        flush_cnt <= flush_cnt + 1'b1;
                end

                S_DRAIN: if (capture && write_idx == LAST_PIXEL[13:0]) begin
                    core_reset_n <= 1'b0;
                    state <= S_SEND;
                end

                S_SEND: begin
                    if (!data_valid)
                        data_valid <= 1'b1;
                    else if (output_fire) begin
                        if (m_axis_tlast) begin
                            data_valid <= 1'b0;
                            state <= S_RESET;
                        end else
                            read_idx <= read_idx + 1'b1;
                    end
                end

                default: begin
                    core_reset_n <= 1'b0;
                    data_valid <= 1'b0;
                    state <= S_RESET;
                end
            endcase
        end
    end

    // Sobel datapath
    top #(
        .IMG_WIDTH  (IMAGE_WIDTH),
        .IMG_HEIGHT (IMAGE_HEIGHT),
        .threshold  (threshold)
    ) u_top (
        .clk           (aclk),
        .rst_n         (core_reset_n),
        .data_in_valid (core_in_valid),
        .data_in       (core_in_data),
        .sobel_data    (core_out_data),
        .sobel_valid   (core_out_valid)
    );

endmodule
