// NES video and sound to HDMI converter
// nand2mario, 2022.9

`timescale 1ns / 1ps

module snes2hdmi #(parameter LOAD_STATUS=0, CRT_STAGE1=0, CRT_BLUR=0, CRT_SCAN=0, OVERSCAN=0, GLOW=0, CURVATURE=0, CONVERGENCE=0, NTSC_COMPOSITE=0, BLOOM=0, PERSISTENCE=0, BEAM_SPOT=0, CRT_REV=0) (
	input clk,      // snes clock
	input resetn,

    // snes video and audio signals
    input dotclk,
    input hblank,
    input vblank,
    input [14:0] rgb5,
    input [8:0] xs, // {x,dotclk}
    input [8:0] ys, // {field,y}

    input [31:0] core_config,
    output [31:0] crt_config_applied,

    input [4:0] load_status,
    output wire load_row,
    output wire [7:0] load_char,
    input overlay,
    input [31:0] osd_window,
    input osd_window_toggle,
    output osd_visible,

    output [7:0] overlay_x,
    output [7:0] overlay_y,
    input [14:0] overlay_color,

    input [15:0] audio_l,
    input [15:0] audio_r,
    input audio_ready,
    output audio_en,

    // frame-sync pause happens during snes_refresh
    input snes_refresh,

	// video clocks
	input clk_pixel,
	input clk_5x_pixel,
	input locked,

    output reg pause_snes_for_frame_sync,

    // output [7:0] led,

	// output signals
	output       tmds_clk_n,
	output       tmds_clk_p,
	output [2:0] tmds_d_n,
	output [2:0] tmds_d_p,
    input [31:0] overscan_widths
);

    localparam FRAMEWIDTH = 1280;       // 720P
    localparam FRAMEHEIGHT = 720;
    localparam TOTALWIDTH = 1650;
    localparam TOTALHEIGHT = 750;
    localparam SCALE = 5;
    localparam VIDEOID = 4;
    localparam VIDEO_REFRESH = 60.0;

    localparam IDIV_SEL_X5 = 3;
    localparam FBDIV_SEL_X5 = 54;
    localparam ODIV_SEL_X5 = 2;
    localparam DUTYDA_SEL_X5 = "1000";
    localparam DYN_SDIV_SEL_X5 = 2;
    
    localparam CLKFRQ = 74250;

    localparam AUDIO_BIT_WIDTH = 16;

    // video stuff
    wire [9:0] cy, frameHeight;
    wire [10:0] cx, frameWidth;
    reg r_active;
    wire [7:0] x, y;                    // SNES pixel position

    //
    // BRAM line buffer for 16 lines. Each pixel is 5:5:5 RGB
    // Each BRAM block holds 4 lines. So 16 lines needs 4 blocks.
    //
    localparam BUF_WIDTH = 5;        // 2 ^ BUF_WIDTH lines
    localparam BUF_SIZE = 1 << BUF_WIDTH;
    reg [14:0] mem [0:BUF_SIZE*256-1];
    reg [BUF_WIDTH+8-1:0] mem_portA_addr;
    wire [8:0] curve_x,curve_y;
    wire curve_rim;
    wire curve_enabled;

    reg [14:0] mem_portA_wdata;
    reg mem_portA_we;
    wire [BUF_WIDTH+8-1:0] mem_portB_addr;
    reg [14:0] mem_portB_rdata;
    reg mem_writeto = 1'b0;     // current line we are writing to. we read from the other line
   
    // We need to do a bit of synchronization as the SNES and HDMI run on separate clocks and they
    // do not align perfectly.
    // - Let SNES execute a bit faster (0.5%) than the HDMI stack. This way we always have enough pixels.
    // - For each frame, we let the SNES run until the first line is rendered, and written to line buffer.
    //   Then we pause the SNES and wait (through pause_snes_for_frame_sync) for HDMI to catch up.
    // - Once HDMI started the frame, start SNES again.
    // With curvature the largest forward displacement is three native rows.
    // Prime six completed rows in the existing 32-row ring before allowing
    // the pixel-domain mailbox to acknowledge the new mode at frame start.
    // Six primed rows cover the three-row warp and the two-row Bloom kernel.
    wire request_lead=core_config[16] && ((CURVATURE && core_config[14]) || (BLOOM && core_config[11]));
    reg prepare_curve=0, lead_ready=0;
    always @(posedge clk)begin
        if(!resetn)begin prepare_curve<=0;lead_ready<=0;end
        else begin
            if(ys[7:0]==0)prepare_curve<=request_lead;
            if(!sync_done && !pause_snes_for_frame_sync && snes_refresh &&
               ys[7:0]==(prepare_curve ? 8'd6 : 8'd1))lead_ready<=prepare_curve;
        end
    end
    wire [31:0] ready_config=(request_lead && !lead_ready) ?
                             (core_config & ~(32'h00004000 | (BLOOM ? 32'h00000800 : 0))) : core_config;
    reg sync_done = 1'b0;
    reg hdmi_first_line;
    reg pause_sync;     // pause for even number of cycles for PPU sdram access to stay in sync
    reg hdmi_first_line_r, hdmi_first_line_rr;
    always @(posedge clk) begin
        hdmi_first_line_r <= hdmi_first_line;
        hdmi_first_line_rr <= hdmi_first_line_r;
        if (pause_snes_for_frame_sync) pause_sync <= ~pause_sync;
        if (~sync_done) begin
            if (~pause_snes_for_frame_sync) begin
                if (ys[7:0] == (prepare_curve ? 8'd6 : 8'd1) && snes_refresh) begin      // halt SNES after first line is buffered
                    pause_snes_for_frame_sync <= 1'b1;
                    pause_sync <= 0;
                end
            end else if (hdmi_first_line_rr && pause_sync) begin                 // HDMI frame start, now resume SNES
                pause_snes_for_frame_sync <= 1'b0;
                sync_done <= 1'b1;
            end
        end else
            pause_snes_for_frame_sync <= 1'b0;
        if (ys[7:0] == 8'd200) sync_done <= 1'b0;               // reset sync_done for next frame
    end
    always @(posedge clk_pixel) begin
        if (cy == 0 && cx >= 11'd160)      
            hdmi_first_line <= 1;
        else
            hdmi_first_line <= 0;
    end

    // BRAM port A read/write
	always_ff @(posedge clk) begin
		if (mem_portA_we) begin
			mem[mem_portA_addr] <= mem_portA_wdata;
		end
	end

    // BRAM port B read
    always_ff @(posedge clk_pixel) begin
        mem_portB_rdata <= mem[mem_portB_addr];
    end

    integer j;
    initial begin
        // On power-up, fill line buffer with a gradient
        for (j = 0; j < 512; j=j+1) begin
            mem[j][14:10] = j;
            mem[j][9:5] = j;
            mem[j][4:0] = j;
        end
    end

    // 
    // Data input
    //
    reg r_dotclk, r_vblank, r_hblank;
    always @(posedge clk) begin
        r_dotclk <= dotclk;
        r_vblank <= vblank;
        mem_portA_we <= 1'b0;
        if (dotclk && ~r_dotclk && ~hblank && ~vblank && ys[7:0] < 224) begin       // on posedge of dotclk, read a pixel
            mem_portA_addr <= {ys[BUF_WIDTH-1:0], xs[8:1]};
            mem_portA_wdata <= rgb5;
            mem_portA_we <= 1'b1;
        end
    end

    always @(posedge clk) begin
        r_hblank <= hblank;
        if (hblank & ~r_hblank) begin       // flip active line on hblank
            mem_writeto <= ~mem_writeto;
        end
    end
    

    // HDMI TX audio - send 32K sampling rate audio
    // Hoarse sound issue: https://github.com/nand2mario/snestang/issues/16
    // SNES average framerate is 60.09881. So we need to pause the SNES a bit every frame to ensure 60 fps HDMI. 
    // For sound, that translate to about 8 samples pause time per frame. So we run our DSP a bit faster to 
    // buffer enough samples before the SNES pause.
    localparam AUDIO_OUT_RATE = 32000;
    localparam AUDIO_DELAY = CLKFRQ * 1000 / AUDIO_OUT_RATE / 2;
    reg [15:0] audio_sample_word [1:0];
    reg [$clog2(AUDIO_DELAY)-1:0] audio_divider;
    reg clk_audio;
    reg audio_rinc;
    wire audio_full, audio_empty;
    wire [31:0] audio_sample;

    always @(posedge clk_pixel) begin
        if (resetn) begin
            audio_rinc <= 0;
            if (audio_divider != AUDIO_DELAY - 1) 
                audio_divider <= audio_divider + 1;
            else begin 
                audio_divider <= 0;
                clk_audio = ~clk_audio;     // generate audio clock @ 32Khz
                // output audio sample on posedge clk_audio
                if (!clk_audio && !audio_empty) begin
                    {audio_sample_word[0], audio_sample_word[1]} <= audio_sample;
                    audio_rinc <= 1'b1;                    
                end
            end
        end
    end

    // Audio sample FIFO for 16 samples
    dual_clk_fifo #(.DATESIZE(32), .ADDRSIZE(4)) audio_fifo (
        .clk(clk), .wrst_n(1'b1), 
        .winc(audio_ready), .wdata({audio_l, audio_r}), .wfull(audio_full),
        .rclk(clk_pixel), .rrst_n(1'b1),
        .rinc(audio_rinc), .rdata(audio_sample), .rempty(audio_empty),
        .almost_full(), .almost_empty()
    );

    //
    // Video
    //
    reg [23:0] composed_rgb;
    wire [23:0] rgb;
    reg active;
    reg [7:0] xx;               // scaled-down pixel position
    reg [7:0] yy;
    reg [10:0] xcnt;
    reg [10:0] ycnt;            // fractional scaling counters
    reg [9:0] cy_r;
    wire [31:0] crt_config_active;
    wire [31:0] overscan_active;
    generate if (OVERSCAN) begin : overscan_config
        // Use the existing frame-boundary mailbox for the independent four-byte word.
        tc_crt_config widths(.clk(clk), .pclk(clk_pixel), .resetn(resetn),
            .requested(overscan_widths), .frame_start(cx==0 && cy==0),
            .active_config(overscan_active), .applied_config());
    end else begin : no_overscan_config
        assign overscan_active=0;
    end endgenerate
    wire row_blur=CRT_STAGE1 && CRT_BLUR && crt_config_active[16] && |crt_config_active[18:17];
    wire row_scan=CRT_STAGE1 && CRT_SCAN && crt_config_active[16] && |crt_config_active[20:19];
    // The mailbox changes during horizontal blanking at frame start.
    // Register the read-address controls before the first game pixel.
    reg blur_enabled=0,scan_enabled=0;
    always @(posedge clk_pixel)begin
        blur_enabled<=row_blur;
        scan_enabled<=row_scan;
    end
    // Current SNES scaler: 256/960 source pixels per output pixel. Three
    // output-pixel lookahead advances at most one source column (carry >=192).
    // Keep the exact original address when blur is inactive, including live writes.
    wire [7:0] xx_three=xx+(xcnt>=11'd192 ? 8'd1 : 8'd0);
    // One output-pixel lookahead for scanline without blur: 960-256=704.
    // The 160-pixel side margin primes the unchanged Y/line-buffer phase.
    wire [7:0] xx_one=xx+(xcnt>=11'd704 ? 8'd1 : 8'd0);
    assign mem_portB_addr = curve_enabled ? {curve_y[BUF_WIDTH-1:0],curve_x[7:0]} :
                            {yy[BUF_WIDTH-1:0], (blur_enabled?xx_three:scan_enabled?xx_one:xx)};
    // Audited SNES path captures only ys[7:0]<224 and scales those 224 rows
    // over 720 output rows. This describes that existing sampled raster; it
    // does not add overscan, half-dot or interlaced-field reconstruction.
    // Each output row spans 224/720 source-row units. Integrate a dark strip
    // of that width at the end of each sampled row; ycnt is the footprint's
    // start phase. All reachable phases are multiples of gcd(224,720)=16.
    function automatic [3:0] sampled_scan_depth(input [10:0] phase,input [1:0] level);
        reg [5:0] index;
        reg [4:0] weight;
        begin
            index=phase[9:4];
            if(index<=17)weight=0;
            else if(index<31)weight=5'(index-17);
            else weight=5'(45-index);
            case(level)
                1:sampled_scan_depth=weight<4?0:weight<11?1:2;
                2:sampled_scan_depth=weight<2?0:weight<6?1:weight<9?2:weight<13?3:4;
                3:case(weight)
                    0:sampled_scan_depth=0;
                    1,2:sampled_scan_depth=1;
                    3,4:sampled_scan_depth=2;
                    5,6:sampled_scan_depth=3;
                    7:sampled_scan_depth=4;
                    8,9:sampled_scan_depth=5;
                    10,11:sampled_scan_depth=6;
                    12,13:sampled_scan_depth=7;
                    default:sampled_scan_depth=8;
                endcase
                default:sampled_scan_depth=0;
            endcase
        end
    endfunction
    reg [3:0] scan_depth=0;
    always @(posedge clk_pixel)begin
        if(!resetn)scan_depth<=0;
        else scan_depth<=CRT_SCAN?sampled_scan_depth(ycnt,crt_config_active[20:19]):4'd0;
    end
    wire osd_pixel;
tc_osd_layer osd_layer(.pclk(clk_pixel),.resetn(resetn),.cx(cx),.cy(cy),
    .active(overlay),.window(osd_window),.window_toggle(osd_window_toggle),
    .x(overlay_x),.y(overlay_y),.pixel(osd_pixel),.visible(osd_visible));
    localparam XSTART = (1280 - 960) / 2;   // 960:720 = 4:3
    localparam XSTOP = (1280 + 960) / 2;

    localparam BLEED_LATENCY = 4;
    localparam GLOW_LATENCY = 6;
    reg glow_enabled=0, bleed_enabled=0;
    reg convergence_enabled=0;
    wire row_persistence=PERSISTENCE && crt_config_active[16] && crt_config_active[10] && cy<FRAMEHEIGHT;
    reg persistence_enabled=0;
    always @(posedge clk_pixel) begin
        if(!resetn) persistence_enabled<=0;
        else if(cx==1) persistence_enabled<=row_persistence;
    end
    reg bloom_enabled=0;
    always @(posedge clk_pixel)begin
        if(!resetn)bloom_enabled<=0;
        else if(cx==1)bloom_enabled<=BLOOM && crt_config_active[16] && crt_config_active[11] && cy<FRAMEHEIGHT;
    end
    always @(posedge clk_pixel) begin
        if(!resetn) convergence_enabled <= 0;
        else if(cx==1) convergence_enabled <= CONVERGENCE && crt_config_active[16] &&
                                               crt_config_active[13] && cy<FRAMEHEIGHT;
    end
    reg display_raw=1, display_filtered=0, display_bleed=0;
    // Spot and Glow share the six-clock centered window and its prefetch.
    wire row_glow = crt_config_active[16] && cy < FRAMEHEIGHT &&
                    ((GLOW && crt_config_active[15]) || (BEAM_SPOT && crt_config_active[9]) || (CRT_REV>=3 && crt_config_active[6]) ||
                     (CRT_REV>=5 && crt_config_active[3]));
    reg spot_on=0, halo_on=0, outer_row=0, focus_on=0, phosphor_color=0;
    always @(posedge clk_pixel) begin
        if(cx==1) begin
            spot_on <= BEAM_SPOT && crt_config_active[16] && crt_config_active[9];
            phosphor_color <= CRT_REV>=5 && crt_config_active[16] && crt_config_active[3];
            focus_on <= CRT_REV>=3 && crt_config_active[16] && crt_config_active[6];
            halo_on <= GLOW && crt_config_active[16] && crt_config_active[15];
        end
        outer_row <= ycnt < 160 || ycnt >= 560;
    end
    wire row_bleed = CRT_STAGE1 && (CRT_BLUR || CRT_SCAN) && crt_config_active[16] && crt_config_active[31] && cy < FRAMEHEIGHT;
    always @(posedge clk_pixel) begin
        if(cx==1) begin
            glow_enabled <= row_glow;
            bleed_enabled <= row_bleed;
            display_bleed <= !row_glow && row_bleed;
            display_filtered <= !row_glow && !row_bleed && (row_blur || row_scan);
            display_raw <= !row_glow && !row_bleed && !(row_blur || row_scan);
        end
    end
    // Advance only the game fetch. OSD, crop and HDMI keep physical screen coordinates.
    generate if(CURVATURE) begin : curve_path
        crt_curvature map(.pclk(clk_pixel),.cx(cx),.cy(cy),.blur(blur_enabled),.scan(scan_enabled),
            .bleed(bleed_enabled),.glow(glow_enabled),.convergence(convergence_enabled),.bloom(bloom_enabled),.persistence(persistence_enabled),.source_x(curve_x),.source_y(curve_y),
            .outside_surface(curve_rim));
        reg curve_q=0;
        always @(posedge clk_pixel)curve_q<=crt_config_active[16] && crt_config_active[14];
        assign curve_enabled=curve_q;
    end else begin : no_curve
        assign curve_x=0;assign curve_y=0;assign curve_rim=0;assign curve_enabled=0;
    end endgenerate
    wire [10:0] sample_x = cx + {8'd0,glow_enabled,glow_enabled,convergence_enabled};

    // All temporal offsets are constant along this line.
    reg [10:0] first_fetch=XSTART-1,last_fetch=XSTOP-1;
    wire [4:0] lead=(glow_enabled ? 5'd6 : 0)+(bleed_enabled ? 5'd4 : 0)+
                    (bloom_enabled ? 5'd1 : 0)+convergence_enabled+(persistence_enabled ? 5'd2 : 0);
    always @(posedge clk_pixel) if(cx==32)begin
        first_fetch<=XSTART-1-lead;last_fetch<=XSTOP-1-lead;
    end
    wire fetch_start=cx==first_fetch;
    wire fetch_stop=cx==last_fetch;
    reg early_active = 0;
    always @(posedge clk_pixel) begin
        if (fetch_start) early_active <= 1;
        else if (fetch_stop) early_active <= 0;
    end
    wire early_fetch = early_active || fetch_start;

    // address calculation
    // Assume the video occupies fully on the Y direction, we are upscaling the video by `720/height`.
    // xcnt and ycnt are fractional scaling counters.
    always @(posedge clk_pixel) begin
        reg active_t;
        reg [10:0] xcnt_next;
        reg [10:0] ycnt_next;
        xcnt_next = xcnt + 256;
        ycnt_next = ycnt + 224;

        active_t = 0;
        if (cx == XSTART - 1) begin
            active_t = 1;
            active <= 1;
        end else if (cx == XSTOP - 1) begin
            active_t = 0;
            active <= 0;
        end

        if ((bleed_enabled || glow_enabled || convergence_enabled || bloom_enabled || persistence_enabled) ? early_fetch : (active_t | active)) begin        // increment xx
            xcnt <= xcnt_next;
            if (xcnt_next >= 960) begin
                xcnt <= xcnt_next - 960;
                xx <= xx + 1;
            end
        end

        cy_r <= cy;
        if (cy[0] != cy_r[0]) begin         // increment yy at new lines
            ycnt <= ycnt_next;
            if (ycnt_next >= 720) begin
                ycnt <= ycnt_next - 720;
                yy <= yy + 1;
            end
        end

        if (cx == 0) begin
            xx <= 0;
            xcnt <= 0;
        end
        
        if (cy == 0) begin
            yy <= 0;
            ycnt <= 0;
        end 

    end

    // Frame-applied settings. BGR555 conversion remains the original bit extension.
    wire [23:0] game_rgb_raw={mem_portB_rdata[4:0],3'b0,
        mem_portB_rdata[9:5],3'b0,mem_portB_rdata[14:10],3'b0};
    wire [23:0] decoded_rgb;
    generate if(NTSC_COMPOSITE) begin : ntsc_path
        reg enable=0,first_row=0;
        always @(posedge clk_pixel)if(cx==1)enable<=crt_config_active[16] && crt_config_active[12];
        always @(posedge clk)first_row<=ys[7:0]==0;
        crt_ntsc_composite #(.ADDR_WIDTH(BUF_WIDTH+8),.DEPTH(BUF_SIZE*256)) decoder(
            .clk(clk),.pclk(clk_pixel),.write_pixel(mem_portA_we),.first_row(first_row),
            .enable(enable),.frame_start(cx==0 && cy==0),.write_addr(mem_portA_addr),.read_addr(mem_portB_addr),
            .native_rgb({mem_portA_wdata[4:0],3'b0,mem_portA_wdata[9:5],3'b0,mem_portA_wdata[14:10],3'b0}),.raw_rgb(game_rgb_raw),.pixel(decoded_rgb));
    end else assign decoded_rgb=game_rgb_raw;
    endgenerate
    wire [23:0] spatial_rgb, source_rgb, persistence_rgb;
    generate if(PERSISTENCE) begin : persistence_path
        crt_persistence #(.RGB_PROFILE(CRT_REV>=4),.HEIGHT(224),.DISPLAY_BITS(BUF_WIDTH+8),.BLOOM_DELAY(1)) decay(
            .clk(clk),.pclk(clk_pixel),.resetn(resetn),.requested(crt_config_applied[16] && crt_config_applied[10]),
            .upcoming_addr({ys[7:0],xs[8:1]}),.write_pixel(mem_portA_we),.native_rgb({mem_portA_wdata[4:0],3'b0,mem_portA_wdata[9:5],3'b0,mem_portA_wdata[14:10],3'b0}),
            .frame_start(cx==0 && cy==0),.read_addr(mem_portB_addr),.bloom(bloom_enabled),
            .write_rgb_profile(crt_config_applied[4]),.read_rgb_profile(crt_config_active[4]),
            .base_rgb(spatial_rgb),.pixel(persistence_rgb));
        assign source_rgb=persistence_enabled ? persistence_rgb : spatial_rgb;
    end else begin
        assign persistence_rgb=0;
        assign source_rgb=spatial_rgb;
    end endgenerate
    generate if(BLOOM)begin : bloom_path
        reg [7:0] source_row;
        always @(posedge clk)source_row<=ys[7:0];
        wire [23:0] lit;
        crt_bloom #(.HEIGHT(224),.ADDR_WIDTH(BUF_WIDTH+8),.DEPTH(BUF_SIZE*256)) mix(
            .clk(clk),.pclk(clk_pixel),.write_pixel(mem_portA_we),
            .source_x(mem_portA_addr[7:0]),.source_y(source_row),.native_rgb({mem_portA_wdata[4:0],3'b0,mem_portA_wdata[9:5],3'b0,mem_portA_wdata[14:10],3'b0}),
            .read_addr(mem_portB_addr),.game_rgb(decoded_rgb),
            .frame_start(cx==0 && cy==0),.result(lit));
        assign spatial_rgb=bloom_enabled ? lit : decoded_rgb;
    end else assign spatial_rgb=decoded_rgb;
    endgenerate
    wire [23:0] game_rgb_crt;
    generate if(CRT_STAGE1)begin : crt_stage1
        tc_crt_config crt_config(.clk(clk),.pclk(clk_pixel),.resetn(resetn),
            .requested(ready_config),.frame_start(cx==0 && cy==0),
            .active_config(crt_config_active),.applied_config(crt_config_applied));
        if(CRT_BLUR || CRT_SCAN)begin : blur_path
            crt_filter #(.ROW_GAINS(GLOW),.REGISTER_CONTROLS(CONVERGENCE)) crt(.pclk(clk_pixel),.resetn(resetn),
                .rgb_in(source_rgb),.config_active(crt_config_active &
                    (CRT_SCAN?32'hffffffff:~32'h00180000) & (CRT_BLUR?32'hffffffff:~32'h00060000)),
                .first_pixel(bleed_enabled ? sample_x==(blur_enabled?XSTART-1-BLEED_LATENCY:XSTART-BLEED_LATENCY) : sample_x==(blur_enabled?XSTART-1:XSTART)),
                .last_pixel(bleed_enabled ? sample_x==(blur_enabled?XSTOP-2-BLEED_LATENCY:XSTOP-1-BLEED_LATENCY) : sample_x==(blur_enabled?XSTOP-2:XSTOP-1)),.scan_depth(scan_depth),
                .rgb_out(game_rgb_crt));
        end else begin : bypass_path
            tc_crt_bypass crt(.rgb_in(source_rgb),.rgb_out(game_rgb_crt));
        end
    end else begin : no_crt
        assign crt_config_active=0;
        assign crt_config_applied=0;
        assign game_rgb_crt=source_rgb;
    end endgenerate

    wire load_pixel;
    generate if(LOAD_STATUS)begin: load_display
        wire [4:0] synced;
        usb_game_cdc #(.WIDTH(5)) status_cdc(.src_clk(clk),.src_resetn(resetn),.src_valid(1'b0),
            .src_data(load_status),.dst_clk(clk_pixel),.dst_resetn(resetn),.dst_data(synced),.dst_valid());
        tc_load_label label(.clk(clk_pixel),.resetn(resetn),.status(synced),
            .frame_start(cx==0 && cy==0),.column(overlay_x[7:3]),.row(overlay_y[7:3]),
            .load_row(load_row),.load_char(load_char));
        // Match the two-clock textdisp latency, including when OSD1 is closed.
        reg [1:0] mask=0;
        always @(posedge clk_pixel)
            mask <= resetn ? {mask[0], load_row && cx>=XSTART && cx<XSTOP && cy<720} : 2'b0;
        assign load_pixel=mask[1];
    end else begin
        assign load_pixel=0; assign load_row=0; assign load_char=8'h20;
    end endgenerate
    wire [23:0] bleed_rgb;
    generate if (CRT_STAGE1 && (CRT_BLUR || CRT_SCAN)) begin : chroma_path
        crt_chroma_bleed bleed(.pclk(clk_pixel), .first_pixel(sample_x==XSTART-BLEED_LATENCY),
        .rgb_in(game_rgb_crt), .rgb_out(bleed_rgb));
    end else begin : no_chroma
        assign bleed_rgb=0;
    end endgenerate
    wire [23:0] pre_glow_rgb = bleed_enabled ? bleed_rgb : game_rgb_crt;
    wire [23:0] game_before_convergence, game_rgb_display;
    generate if(CONVERGENCE) begin : convergence_path
        crt_convergence #(.LEFT(XSTART),.RIGHT(XSTOP)) beams(
            .pclk(clk_pixel),.enabled(convergence_enabled),.x(cx),.y(cy),.position_mode(CRT_REV>=3 && crt_config_active[5]),
            .ahead(game_before_convergence),.pixel(game_rgb_display));
    end else begin : no_convergence
        assign game_rgb_display=game_before_convergence;
    end endgenerate
    generate if (GLOW || BEAM_SPOT) begin : glow_path
        wire [23:0] halo_rgb;
        crt_short_glow #(.BEAM_SPOT(BEAM_SPOT),.CRT_REV(CRT_REV)) glow(.pclk(clk_pixel),
            // The focus result reaches the compositor two clocks later,
            // with one extra clock when convergence centers the stream.
            .focus(focus_on && (cy<96 || cy>=624 ||
                (convergence_enabled ? cx<XSTART+144-3 || cx>=XSTOP-144-3 :
                                       cx<XSTART+144-2 || cx>=XSTOP-144-2))),
            .emission(phosphor_color),.spot(spot_on),.halo(halo_on),.outer_row(outer_row),
            .valid(convergence_enabled ? (cx >= XSTART-GLOW_LATENCY-1 && cx < XSTOP-GLOW_LATENCY-1) :
                   (cx >= XSTART-GLOW_LATENCY && cx < XSTOP-GLOW_LATENCY)),
            .pixel(pre_glow_rgb), .result(halo_rgb));
        assign game_before_convergence = ({24{display_raw}} & source_rgb) |
                                  ({24{display_filtered}} & game_rgb_crt) |
                                  ({24{display_bleed}} & bleed_rgb) |
                                  ({24{glow_enabled}} & halo_rgb);
    end else begin : no_glow
        assign game_before_convergence = pre_glow_rgb;
    end endgenerate
    // calc rgb value to hdmi
    always @(posedge clk_pixel) begin
        if (load_pixel) composed_rgb <= {overlay_color[4:0],3'b0,overlay_color[9:5],3'b0,overlay_color[14:10],3'b0};
        else if (active) begin
            if (osd_pixel)
                composed_rgb <= {overlay_color[4:0],3'b0,overlay_color[9:5],3'b0,overlay_color[14:10],3'b0};       // BGR5 to RGB8
            else
                composed_rgb <= game_rgb_display;
        end else
            composed_rgb <= 24'h303030;
    end

    generate if (CRT_STAGE1 && (CRT_BLUR || CRT_SCAN)) begin : phosphor_path
        wire [23:0] phosphor_rgb;
        crt_phosphor_mask #(.CRT_REV(CRT_REV)) phosphors(
            .pclk(clk_pixel), .resetn(resetn), .before_first(cx==XSTART-1),
            .row_bank(cy[1]),.wide(crt_config_active[8]),.odd_row(cy[0]), .game_pixel(crt_config_active[16] && active && cy<FRAMEHEIGHT && !osd_pixel && !load_pixel),
            .game_rgb(game_rgb_display), .gamma_mode(crt_config_active[25:24]),
        .temperature(crt_config_active[27:26]), .mode(crt_config_active[23:22]), .composed_rgb(composed_rgb), .rgb_out(phosphor_rgb));
        crt_screen_edges #(.RF_NOISE(CRT_REV>=2),.CURVATURE(CURVATURE),.LEFT(XSTART), .RIGHT(XSTOP), .HEIGHT(FRAMEHEIGHT)) edges(
            .pclk(clk_pixel), .resetn(resetn), .game_pixel(crt_config_active[16] && active && cy<FRAMEHEIGHT && !osd_pixel && !load_pixel),
            .rf(crt_config_active[7] && crt_config_active[12]),.curve_rim(curve_enabled && curve_rim),.vignette(crt_config_active[28]), .rounded(crt_config_active[29]),
            .overscan(crt_config_active[30]), .widths(overscan_active),
            .x(cx), .y(cy), .pixel(phosphor_rgb), .rgb_out(rgb));
    end else begin : no_phosphor
        assign rgb = composed_rgb;
    end endgenerate

    // HDMI output.
    logic[2:0] tmds;

    hdmi #( .VIDEO_ID_CODE(VIDEOID), 
            .DVI_OUTPUT(0), 
            .VIDEO_REFRESH_RATE(VIDEO_REFRESH),
            .IT_CONTENT(1),
            .AUDIO_RATE(AUDIO_OUT_RATE), 
            .AUDIO_BIT_WIDTH(AUDIO_BIT_WIDTH),
            .START_X(0),
            .START_Y(0) )

    hdmi( .clk_pixel_x5(clk_5x_pixel), 
          .clk_pixel(clk_pixel), 
          .clk_audio(clk_audio),
          .rgb(rgb), 
          .reset( ~resetn ),
          .audio_sample_word(audio_sample_word),
          .tmds(tmds), 
          .tmds_clock(tmdsClk), 
          .cx(cx), 
          .cy(cy),
          .frame_width( frameWidth ),
          .frame_height( frameHeight ) );

    // Gowin LVDS output buffer
    ELVDS_OBUF tmds_bufds [3:0] (
        .I({clk_pixel, tmds}),
        .O({tmds_clk_p, tmds_d_p}),
        .OB({tmds_clk_n, tmds_d_n})
    );

endmodule
