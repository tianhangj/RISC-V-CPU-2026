module axi_bridge #(
    parameter integer LD_ID_WIDTH = 6,
    parameter integer AXI_RD_OUTSTANDING = 16, // 读请求队列数量
    parameter integer AXI_WR_OUTSTANDING = 16, // 写请求队列数量
    parameter integer GEN_WIDTH = 16,
    parameter integer IF_ID_WIDTH = 3
) (
    input logic clock, reset,
    input logic if_req_valid,
    output logic if_req_ready,
    /*
     * if_req_payload[34:0]：ICache 向 Bridge 发出的单 word 读请求
     * id   [34:32]：缓存行内 word 编号
     * addr [31: 0]：需要读取的 32 位 word 的字节地址
     */
    input logic [IF_REQ_BITS-1:0] if_req_payload,
    output logic if_rsp_valid,
    /*
     * if_rsp_payload[34:0]：Bridge 返回给 ICache 的单 word 读响应
     * id   [34:32]：缓存行内 word 编号，与请求中的 id 一致
     * data [31: 0]：从外部内存读取的 32 位数据
     */
    output logic [IF_RSP_BITS-1:0] if_rsp_payload,

    input logic ld_req_valid,
    output logic ld_req_ready,
    /*
     * ld_req_payload[53:0]: dcache 向 Bridge 发出的单 word 读请求
     * gen  [53:38]：Load 请求代际编号
     * id   [37:32]：Load Queue 表项下标
     * addr [31: 0]：按 4 字节对齐的访存地址
     */
    input logic [LD_REQ_BITS-1:0] ld_req_payload,
    output logic ld_rsp_valid,
    /*
     * ld_rsp_payload[53:0]：Bridge 返回给 dcache 的单 word 读响应
     * gen  [53:38]：原 Load 请求的代际编号
     * id   [37:32]：原 Load 请求的 Load Queue 表项下标
     * data [31: 0]：从外部内存读取的 32 位原始数据
     */
    output logic [LD_RSP_BITS-1:0] ld_rsp_payload,

    input logic st_req_valid,
    output logic st_req_ready,
    /*
     * st_req_payload[67:0]: dcache 向 Bridge 发出的单 word 写请求
     * addr [67:36]：按 4 字节对齐的写入地址
     * data [35: 4]：需要写入的 32 位数据
     * strb [ 3: 0]：4 个字节对应的写使能
     */
    input logic [WRITE_REQ_BITS-1:0] st_req_payload,
    output logic st_rsp_valid, // 给 dcache 通知写事务完成

    // AXI4-Lite 接口
    // AR：读地址通道
    output logic [31:0] araddr, // 需要读取的地址
    output logic arvalid,       // Bridge 有有效的读地址需要发送
    input logic arready,        // 外部 AXI 从设备可以接收读地址
    // R：读数据通道
    input logic [31:0] rdata,   // 读取到的数据
    input logic [1:0] rresp,    // 读取状态码
    input logic rvalid,         // 外部 AXI 从设备有有效的读响应
    output logic rready,        // 读响应接收成功
    // AW：写地址通道
    output logic [31:0] awaddr, // 需要写入的字节地址
    output logic awvalid,       // Bridge 有有效的写地址需要发送
    input logic awready,        // 外部 AXI 从设备可以接收写地址
    // W：写数据通道
    output logic [31:0] wdata,  // 需要写入的数据
    output logic [3:0] wstrb,   // 4 个字节对应的写使能
    output logic wvalid,        // Bridge 有有效的写数据需要发送
    input logic wready,         // 外部 AXI 从设备可以接收写数据
    // B：写响应通道
    input logic [1:0] bresp,    // 写响应状态码
    input logic bvalid,         // 外部 AXI 从设备有有效的写响应
    output logic bready         // Bridge 可以接收写响应
);
    localparam integer IF_REQ_BITS = IF_ID_WIDTH + 32;
    localparam integer IF_RSP_BITS = IF_ID_WIDTH + 32;
    localparam integer LD_REQ_BITS = GEN_WIDTH + LD_ID_WIDTH + 32;
    localparam integer LD_RSP_BITS = GEN_WIDTH + LD_ID_WIDTH + 32;
    localparam integer WRITE_REQ_BITS = 68;
    localparam integer QW = (AXI_RD_OUTSTANDING > 1) ? $clog2(AXI_RD_OUTSTANDING) : 1;
    localparam integer CW = $clog2(AXI_RD_OUTSTANDING + 1);
    localparam integer MIDW = (LD_ID_WIDTH > IF_ID_WIDTH) ? LD_ID_WIDTH : IF_ID_WIDTH;

    logic [QW-1:0] enqueue_q;  // 下一个读请求的入队位置
    logic [QW-1:0] ar_q;       // 下一个待发送 AR 的请求位置
    logic [QW-1:0] response_q; // 下一个待接收 R 响应的请求位置

    logic [CW-1:0] unsent_q;   // 已入队但尚未发送 AR 的请求数
    logic [CW-1:0] sent_q;     // 已发送 AR 但尚未收到 R 的请求数

    logic prefer_load;         // IF 与 Load 竞争时是否优先 Load  

    wire space = (unsent_q + sent_q) < AXI_RD_OUTSTANDING; // 读队列是否还有空间

    wire read_accept = // 接受 IF 或 Load 请求
        (if_req_valid && if_req_ready) || 
        (ld_req_valid && ld_req_ready);
    wire accept_load = ld_req_valid && ld_req_ready; // 接受的是 Load 请求

    wire ar_fire = arvalid && arready; // 成功发送读地址
    wire r_fire = rvalid && rready; // 成功接收读数据
    wire st_accept = st_req_valid && st_req_ready; // 成功接收 Store 请求

    localparam integer WQW = (AXI_WR_OUTSTANDING > 1) ? $clog2(AXI_WR_OUTSTANDING) : 1;
    localparam integer WCW = $clog2(AXI_WR_OUTSTANDING + 1);
    
    logic [WQW-1:0] write_tail; // 下一个 Store 的入队位置
    logic [WQW-1:0] aw_head;    // 下一个待发送 AW 的请求位置
    logic [WQW-1:0] w_head;     // 下一个待发送 W 的请求位置

    logic [WCW-1:0] write_count; // 尚未收到 B 响应的全部写请求数
    logic [WCW-1:0] aw_count;    // 尚未发送 AW 的写请求数
    logic [WCW-1:0] w_count;     // 尚未发送 W 的写请求数

    wire aw_fire = awvalid && awready; // 成功发送写地址
    wire w_fire = wvalid && wready; // 成功发送写数据

    localparam integer META_BITS=GEN_WIDTH+MIDW+1;

    // 提取需要读取的地址
    wire [31:0] accepted_address = accept_load ? 
          ld_req_payload[31:0]
        : if_req_payload[31:0];  

    wire [META_BITS-1:0] accepted_meta = accept_load ?
        {
            ld_req_payload[32+LD_ID_WIDTH +: GEN_WIDTH], // load 的 generation
            MIDW'(ld_req_payload[32 +: LD_ID_WIDTH]),    // load 的 id
            1'b1
        } :
        {
            {GEN_WIDTH{1'b0}},                           // if 没有 generation
            MIDW'(if_req_payload[32 +: IF_ID_WIDTH]),    // if 的 id
            1'b0
        };
        

    payload_ram #( // AR 对应 SRAM
        .DEPTH(AXI_RD_OUTSTANDING),
        .WIDTH(32)
    ) read_addresses (
        .clock(clock),
        .reset(reset),
        .write_valid(read_accept), // read_accept 判断是否需要写入 
        .write_addr(enqueue_q), // 写入 enqueue_q
        .write_data(accepted_address), // 写入的读地址
        .read_addr(ar_q), // 读下一个要发送的位置
        .read_data(araddr) // 读出的地址直接连接 AXI
    );

    wire [META_BITS-1:0] response_meta; // 当前等待读响应的请求的身份信息
    payload_ram #( // Read 元数据对应 SRAM
        .DEPTH(AXI_RD_OUTSTANDING),
        .WIDTH(META_BITS)
    ) read_identities (
        .clock(clock),
        .reset(reset),
        .write_valid(read_accept),  // 和上面一样的写使能和写地址
        .write_addr(enqueue_q), 
        .write_data(accepted_meta), // 写入 accepted meta
        .read_addr(response_q),     // 等待接收响应的位置
        .read_data(response_meta)   // 当前响应的 meta
    );

    wire [2*WRITE_REQ_BITS-1:0] write_ports; // 写请求 RAM 的两个读端口拼接起来的数据
    payload_ram #(
        .DEPTH(AXI_WR_OUTSTANDING),
        .WIDTH(WRITE_REQ_BITS),
        .READ_PORTS(2)
    ) write_requests (
        .clock(clock),
        .reset(reset),
        .write_valid(st_accept),
        .write_addr(write_tail),
        .write_data(st_req_payload), // {addr, data, strb}
        .read_addr({w_head,aw_head}),
        .read_data(write_ports) // aw_head 和 w_head 分别对应的请求
    );

    always_comb begin // round-robin 仲裁 if 和 load
        if_req_ready = 0;
        ld_req_ready = 0;
        if (space) begin
            if (if_req_valid && ld_req_valid) begin // 都有，由 prefer_load 控制
                if_req_ready = !prefer_load;
                ld_req_ready = prefer_load;
            end else begin // 谁有请求就接收谁
                if_req_ready = if_req_valid;
                ld_req_ready = ld_req_valid;
            end
        end
    end

    assign arvalid = unsent_q != 0; // 存在未发送的时候 AR valid
    assign rready = sent_q != 0;    // 存在未完成的时候 R ready

    assign if_rsp_valid = r_fire && !response_meta[0]; // 接收到了 if 读数据
    assign ld_rsp_valid = r_fire && response_meta[0];  // 接收到了 load 读数据
    
    // 两种情况对应的 payload
    assign if_rsp_payload = {response_meta[1 +: IF_ID_WIDTH], rdata};
    assign ld_rsp_payload = {response_meta[META_BITS-1 -: GEN_WIDTH], response_meta[1 +: LD_ID_WIDTH], rdata};
   
    // 写请求队列未满时，允许接受新的 Store 请求
    assign st_req_ready = write_count < AXI_WR_OUTSTANDING;
    // AW 通道的数据
    assign awaddr = write_ports[WRITE_REQ_BITS-1 -: 32];
    // W 通道的数据
    assign wdata = write_ports[WRITE_REQ_BITS+4 +: 32];
    assign wstrb = write_ports[WRITE_REQ_BITS +: 4];

    assign awvalid = aw_count != 0; // 存在尚未发送写地址的请求时，AW 有效
    assign wvalid = w_count != 0; // 存在尚未发送写数据的请求时，W 有效

    // 至少存在一个 AW 和 W 均已发送的未完成 Store 时，才接收 B
    assign bready = write_count > aw_count && write_count > w_count;
    assign st_rsp_valid = bvalid && bready; // B 握手成功，向 LSU 报告

    always_ff @(posedge clock) begin
        if (reset) begin // 同步复位
            enqueue_q <= 0;
            ar_q <= 0;
            response_q <= 0;
            unsent_q <= 0;
            sent_q <= 0;
            prefer_load <= 0;
            write_tail <= 0;
            aw_head <= 0;
            w_head <= 0;
            write_count <= 0;
            aw_count <= 0;
            w_count <= 0;
        end else begin
            if (read_accept) begin // 接受新读请求后，将入队指针向前移动
                // 支持非 2 的幂的深度
                enqueue_q <= (enqueue_q == AXI_RD_OUTSTANDING-1) ? 0 : enqueue_q + 1'b1;
                // 更新仲裁优先级
                prefer_load <= !accept_load;
            end
            
            // AR 和 R 指针更新
            if (ar_fire) ar_q <= (ar_q == AXI_RD_OUTSTANDING-1) ? 0 : ar_q + 1'b1;
            if (r_fire) response_q <= (response_q == AXI_RD_OUTSTANDING-1) ? 0 : response_q + 1'b1;
            // 更新两个读计数器
            unsent_q <= unsent_q + read_accept - ar_fire; // 新请求入队时增加 unsent，AR 发送成功时减少 unsent
            sent_q <= sent_q + ar_fire - r_fire; // AR 发送成功时增加 sent，R 返回成功时减少 sent

            // 写请求指针更新
            if (st_accept) begin
                write_tail <= (write_tail == AXI_WR_OUTSTANDING-1) ? 0 : write_tail + 1'b1;
            end
            if (aw_fire) aw_head <= (aw_head == AXI_WR_OUTSTANDING-1) ? 0 : aw_head + 1'b1;
            if (w_fire) w_head <= (w_head == AXI_WR_OUTSTANDING-1) ? 0 : w_head + 1'b1;
            // 更新三个写计数器
            // 未完成 Store 总数：接受新 Store 时增加，收到 B 响应时减少
            write_count <= write_count + st_accept - st_rsp_valid;
            // 待发送 AW 数量：接受新 Store 时增加，AW 握手时减少
            aw_count <= aw_count + st_accept - aw_fire;
            // 待发送 W 数量：接受新 Store 时增加，W 握手时减少
            w_count <= w_count + st_accept - w_fire;
        end
    end
endmodule
