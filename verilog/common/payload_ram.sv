// Always-read SRAM words with one bypass after each selected read. Queue
// ownership/validity stays with the caller; no payload reset is required.
module payload_ram #(
    parameter integer DEPTH = 16, // 存储单位的数量
    parameter integer WIDTH = 32, // WIDTH 为读取单位，大小字节
    parameter integer READ_PORTS = 1 // 支持多个读口，单个写口
) (
    input wire clock, reset,
    input wire write_valid,
    input wire [IW-1:0] write_addr,
    input wire [WIDTH-1:0] write_data,
    input wire [READ_PORTS*IW-1:0] read_addr,
    output wire [READ_PORTS*WIDTH-1:0] read_data
);
    localparam integer IW=(DEPTH>1)?$clog2(DEPTH):1;
    localparam integer GROUPS=(WIDTH+15)/16; // 每 16 个一组，减小扇出
    localparam integer WRITE_BRANCHES=(DEPTH+1)/2; // 每 2 个 SRAM 共享一个写支路

    // 所有 SRAM 的读出数据
    wire [DEPTH*WIDTH-1:0] words;
    
    // 记录最后一次写入的信息
    reg last_valid;
    reg [IW-1:0] last_addr;
    reg [WIDTH-1:0] last_data;
    always @(posedge clock) begin
        if (reset) last_valid<=0;
        else last_valid<=write_valid;
        if (write_valid) begin
            last_addr<=write_addr; last_data<=write_data;
        end
    end

    // 写数据，复制 WRITE_BRANCHES 份
    wire [WRITE_BRANCHES*WIDTH-1:0] distributed_data;
    (* keep_hierarchy, keep *) signal_fanout #(.WIDTH(WIDTH), .BRANCHES(WRITE_BRANCHES))
        distribute_write(write_data,distributed_data);

    // 所有的真正 SRAM
    for (genvar slot=0; slot<DEPTH; slot=slot+1) begin : g_word
        sram_fakeram #(
            .DEPTH(1),
            .WIDTH(WIDTH))
        word (
            .clk(clock),
            .en(1'b1), // 总是启用
            .we(!reset && write_valid && write_addr==IW'(slot)),
            .wmask(1'b1),
            .addr(1'    b0),
            .wdata(distributed_data[(slot/2)*WIDTH +: WIDTH]),
            .rdata(words[slot*WIDTH +: WIDTH]));
    end

    for (genvar port=0; port<READ_PORTS; port=port+1) begin : g_read
        wire [IW-1:0] addr=read_addr[port*IW +: IW]; // 对应的读地址

        // 每个 word、每个分组的选择信号
        // 生成 groups 个 one-hot 编码
        wire [DEPTH*GROUPS-1:0] select_word; 
        for (genvar slot=0; slot<DEPTH; slot=slot+1) begin : g_select
            (* keep_hierarchy, keep *) signal_fanout #(.BRANCHES(GROUPS)) distribute(
                addr==IW'(slot),select_word[slot*GROUPS +: GROUPS]);
        end

        wire [GROUPS-1:0] select_last; // bypass 选择信号
        (* keep_hierarchy, keep *) signal_fanout #(.BRANCHES(GROUPS)) distribute_last(
            last_valid && addr==last_addr,select_last);
        
        reg [WIDTH-1:0] selected; // SRAM 选择结果，尚未经过 bypass
        always @* begin
            selected=0;
            for (integer slot=0; slot<DEPTH; slot=slot+1)
                for (integer bit_no=0; bit_no<WIDTH; bit_no=bit_no+1)
                    selected[bit_no]=selected[bit_no] |
                        (words[slot*WIDTH+bit_no] & select_word[slot*GROUPS+bit_no/16]);
        end
        
        for (genvar chunk=0; chunk<GROUPS; chunk=chunk+1) begin : g_bypass
            localparam integer BASE=16*chunk;
            localparam integer BITS=(WIDTH-BASE>16)?16:WIDTH-BASE;
            assign read_data[port*WIDTH+BASE +: BITS]=select_last[chunk]?
                last_data[BASE +: BITS]:selected[BASE +: BITS];
        end
    end
endmodule
