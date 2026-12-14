`timescale 1ns / 1ps

// Drive away from the rising edge and score only accepted transfers.
module tb_axis;
    localparam int N = 128 * 128;
    logic aclk = 0, aresetn = 0;
    logic s_axis_tvalid = 0, s_axis_tlast = 0, s_axis_tready;
    logic [7:0] s_axis_tdata = 0;
    logic m_axis_tvalid, m_axis_tlast, m_axis_tready = 0, frame_error;
    logic [7:0] m_axis_tdata;
    logic [7:0] image [0:N-1], golden [0:N-1];

    sobel_axi_wrapper dut (.*);
    always #5 aclk = ~aclk;

    int frames = 0, pixel = 0, stalls = 0;
    int first_stalls = 0, last_stalls = 0;
    bit stalled = 0, allow_output = 0, expect_black = 0;
    logic [8:0] held;

    always @(posedge aclk) begin
        if (!aresetn) begin
            stalled = 0;
            pixel = 0;
        end else begin
            if (stalled && (m_axis_tvalid !== 1'b1 ||
                            {m_axis_tlast, m_axis_tdata} !== held))
                $fatal(1, "Output changed while stalled at pixel %0d", pixel);
            stalled = m_axis_tvalid && !m_axis_tready;
            held = {m_axis_tlast, m_axis_tdata};
            if (stalled) begin
                stalls++;
                if (pixel == 0) first_stalls++;
                if (pixel == N-1) last_stalls++;
            end
            if (m_axis_tvalid) begin
                if (!allow_output) $fatal(1, "Output outside a validated frame");
                if (m_axis_tlast !== (pixel == N-1))
                    $fatal(1, "Bad output TLAST at pixel %0d", pixel);
                if (m_axis_tdata !== (expect_black ? 8'd0 : golden[pixel]))
                    $fatal(1, "Wrong data at frame %0d pixel %0d", frames, pixel);
                if (m_axis_tready) begin
                    pixel++;
                    if (pixel == N) begin
                        pixel = 0;
                        frames++;
                    end
                end
            end
        end
    end

    // Enter and return on falling edges. Keep data and TLAST stable until ready.
    task automatic packet(input int length, input bit terminate, input bit black);
        for (int i = 0; i < length; i++) begin
            if ($urandom_range(0, 4) == 0) begin
                s_axis_tvalid = 0;
                s_axis_tlast = 1; // Must be ignored while TVALID is low.
                @(negedge aclk);
            end
            s_axis_tvalid = 1;
            s_axis_tdata = black ? 8'd0 : image[i % N];
            s_axis_tlast = terminate && i == length-1;
            do @(posedge aclk); while (!s_axis_tready);
            @(negedge aclk);
            // By beat N we must have seen an exact-length delimiter.
            if (frame_error !== ((i >= N-1 && !(length == N && terminate)) ||
                                 (s_axis_tlast && i < N-1)))
                $fatal(1, "Wrong error flag for length %0d at beat %0d", length, i+1);
        end
        s_axis_tvalid = 0;
        s_axis_tlast = 0;
    endtask

    task automatic reset_dut;
        aresetn = 0;
        allow_output = 0;
        repeat (4) @(negedge aclk);
        if (m_axis_tvalid || frame_error) $fatal(1, "Reset failed");
        aresetn = 1;
    endtask

    task automatic receive_frame(input bit black);
        int target;
        target = frames + 1;
        expect_black = black;
        allow_output = 1;
        m_axis_tready = 0;
        while (!m_axis_tvalid) @(negedge aclk);
        repeat (64) @(negedge aclk);
        while (pixel != N-1) begin
            m_axis_tready = ($urandom_range(0, 2) != 0);
            @(negedge aclk);
        end
        m_axis_tready = 0;
        repeat (32) @(negedge aclk);
        m_axis_tready = 1;
        @(negedge aclk);
        if (frames != target || frame_error) $fatal(1, "Frame did not complete");
        allow_output = 0;
    endtask

    initial begin
        repeat (500000) @(posedge aclk);
        $fatal(1, "AXI test timed out");
    end

    initial begin
        $readmemh("input_gray.mem", image);
        $readmemh("golden_sobel.mem", golden);
        @(negedge aclk);
        reset_dut();

        // Early TLAST before and after the Sobel pipeline has produced pixels.
        packet(1, 1, 0);
        packet(N-1, 1, 0);
        packet(N, 1, 0);
        // Offer the next frame before this one has drained.
        fork
            receive_frame(0);
            packet(N, 1, 1);
        join
        receive_frame(1);

        // Overlong packet: discard through the late delimiter, then recover.
        packet(N+37, 1, 1);
        packet(N, 1, 0);
        receive_frame(0);

        // No delimiter: remain in discard until an explicit reset.
        packet(N, 0, 0);
        repeat (256) @(negedge aclk);
        if (!frame_error || !s_axis_tready) $fatal(1, "Expected discard state");
        reset_dut();

        // Reset must cancel even an outstanding stalled output.
        m_axis_tready = 0;
        packet(N, 1, 1);
        expect_black = 1;
        allow_output = 1;
        while (!m_axis_tvalid) @(negedge aclk);
        repeat (10) @(negedge aclk);
        reset_dut();
        packet(N, 1, 0);
        receive_frame(0);
        repeat (256) @(negedge aclk);
        if (frames != 4 || first_stalls < 256 || last_stalls < 128 ||
            stalls <= first_stalls + last_stalls)
            $fatal(1, "Insufficient frame or stall coverage");
        $display("AXI STATUS: PASS! %0d pixels, %0d stalled cycles, 0 errors",
                 frames*N, stalls);
        $finish;
    end
endmodule
