// Centered 5 by 5 highlight kernel in native game pixels. Borders are black
// outside the source raster. The HDMI port reads the same address as game RGB.
module crt_bloom #(parameter HEIGHT=240, ADDR_WIDTH=16, DEPTH=256*HEIGHT)(
    input wire clk, pclk, write_pixel,
    input wire [7:0] source_x, source_y,
    input wire [23:0] native_rgb, game_rgb,
    input wire [ADDR_WIDTH-1:0] read_addr,
    input wire frame_start,
    output reg [23:0] result
);
    // Two blank samples finish the right edge. Two blank lines after the
    // last visible row finish the bottom edge within native vertical blanking.
    reg padding=0;
    reg [8:0] pad_x=0,pad_y=0;
    always @(posedge clk) begin
        if(write_pixel)begin
            padding<=source_x==255;
            pad_x<=256;pad_y<={1'b0,source_y};
        end else if(padding)begin
            if(pad_x!=257)pad_x<=pad_x+1'b1;
            else if(pad_y>=HEIGHT-1 && pad_y<HEIGHT+1)begin
                pad_x<=0;pad_y<=pad_y+1'b1;
            end else padding<=0;
        end
    end
    wire strobe=write_pixel || padding;
    wire [8:0] x=write_pixel ? {1'b0,source_x} : pad_x;
    wire [8:0] y=write_pixel ? {1'b0,source_y} : pad_y;
    wire [5:0] luma={2'b0,native_rgb[23:20]}+{1'b0,native_rgb[15:12],1'b0}+{2'b0,native_rgb[7:4]};
    wire [2:0] highlight=write_pixel && luma[5] ? luma[4:2] : 0;
    reg [2:0] h1=0,h2=0,h3=0,h4=0;
    reg [5:0] horizontal;
    reg [8:0] row;
    reg [7:0] column;
    reg h_valid=0;
    // [1 2 3 2 1] in each direction. Horizontal maximum is 63.
    always @(posedge clk)begin
        h_valid<=strobe && x>=2;
        if(strobe)begin
            h1<=highlight;
            h2<=x==0 ? 0 : h1;
            h3<=x==0 ? 0 : h2;
            h4<=x==0 ? 0 : h3;
            horizontal<=highlight+{h1,1'b0}+{h2,1'b0}+h2+{h3,1'b0}+h4;
            column<=x[7:0]-8'd2;
            row<=y;
        end
    end
    // Single-clock synchronous line history. Each address is read one
    // clock before it is written. Top padding excludes previous-frame rows.
    reg [23:0] lines[0:255] /* synthesis syn_ramstyle="block_ram" */;
    reg [23:0] previous;
    reg [5:0] current;
    reg [7:0] col_q;
    reg [8:0] row_q;
    reg v_valid=0;
    always @(posedge clk)begin
        v_valid<=h_valid;
        if(h_valid)begin
            previous<=lines[column];current<=horizontal;
            col_q<=column;row_q<=row;
        end
        if(v_valid)lines[col_q]<={previous[17:0],current};
    end
    wire [5:0] at1=row_q>=1 ? previous[5:0] : 0;
    wire [5:0] at2=row_q>=2 ? previous[11:6] : 0;
    wire [5:0] at3=row_q>=3 ? previous[17:12] : 0;
    wire [5:0] at4=row_q>=4 ? previous[23:18] : 0;
    reg [9:0] weighted;
    reg [ADDR_WIDTH-1:0] target;
    reg store=0, last=0, complete=0;
    always @(posedge clk)begin
        store<=v_valid && row_q>=2;
        weighted<=current+{at1,1'b0}+{at2,1'b0}+at2+{at3,1'b0}+at4;
        target<={row_q[7:0]-8'd2,col_q};
        last<=row_q==HEIGHT+1 && col_q==255;
    end
    reg [5:0] field[0:DEPTH-1] /* synthesis syn_ramstyle="block_ram" */;
    reg seen_origin=0;
    always @(posedge clk)begin
        if(write_pixel && source_y==0 && source_x==0)seen_origin<=1;
        if(store)begin
            field[target]<=|weighted[9:7] ? 6'd63 : weighted[6:1];
            if(last && seen_origin)complete<=1;
        end
    end
    (* async_reg="true" *) reg [1:0] ready_sync=0;
    reg ready=0;
    reg [5:0] light;
    always @(posedge pclk)begin
        ready_sync<={ready_sync[0],complete};
        if(frame_start)ready<=ready_sync[1];
        light<=field[read_addr];
    end
    // Warm halation is added to the existing colour; saturate at white.
    // Register the mix before the previous CRT filters; the scaler fetches
    // one pixel early only while this path is selected.
    function automatic [7:0] add_light(input [7:0] base,input [5:0] extra);
        reg [8:0] sum;
        begin sum={1'b0,base}+extra;add_light=sum[8] ? 8'hff : sum[7:0];end
    endfunction
    wire [5:0] energy=ready ? light : 0;
    always @(posedge pclk) begin
        result<={add_light(game_rgb[23:16],energy),
                 add_light(game_rgb[15:8],energy-(energy>>2)),
                 add_light(game_rgb[7:0],energy>>1)};
    end
endmodule
