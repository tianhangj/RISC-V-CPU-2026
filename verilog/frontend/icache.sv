module icache #(
    parameter integer FETCH_WIDTH = 2,
    parameter integer FETCH_QUEUE_DEPTH = 16,
    parameter integer ICACHE_SIZE_BYTES = 2048,
    parameter integer ICACHE_WAYS = 1,
    parameter integer ICACHE_LINE_BYTES = 64,
    parameter integer GEN_WIDTH = 16
) (
    input logic clock, reset,
    // 分支跳转等引起的取指重定向
    input logic fetch_redirect_valid,
    // 来自 fetch 的取指信号
    input logic ic_req_valid,
    output logic ic_req_ready,
    /*
     * ic_req_payload[53:0]：取指请求，保证在同一个缓存行中
     * gen  [53:38]：取指代际编号
     * id   [37:34]：取指队列起始下标
     * count[33:32]：请求指令数量
     * addr [31: 0]：起始指令地址
     */
    input logic [IC_REQ_BITS-1:0] ic_req_payload,
    output logic ic_rsp_valid,
    /*
     * ic_rsp_payload[85:0]：取指响应
     * gen  [85:70]：取指代际编号
     * id   [69:66]：取指队列起始下标
     * count[65:64]：有效指令数量
     * inst1[63:32]：第二条指令
     * inst0[31: 0]：第一条指令
     */
    output logic [IC_RSP_BITS-1:0] ic_rsp_payload,
    
    // 发往 axi_bridge 的信号
    output logic if_req_valid,
    input logic if_req_ready,
    /*
     * if_req_payload[35:0]：存储器读请求
     * word_id[35:32]：缓存行内的 Word 编号，用于标识应该放入哪个缓存行
     * addr   [31: 0]：读取的字节地址
     */
    output logic [IF_REQ_BITS-1:0] if_req_payload,
    input logic if_rsp_valid,
    /*
     * if_rsp_payload[35:0]：存储器读响应
     * word_id[35:32]：缓存行内的 Word 编号
     * data   [31: 0]：返回的 32-bit 数据
     */
    input logic [IF_RSP_BITS-1:0] if_rsp_payload
);
    localparam integer FIDW = (FETCH_QUEUE_DEPTH > 1) ? $clog2(FETCH_QUEUE_DEPTH) : 1;
    localparam integer DCW = $clog2(FETCH_WIDTH+1);
    localparam integer IF_ID_WIDTH = $clog2(ICACHE_LINE_BYTES/4);
    localparam integer IC_REQ_BITS = GEN_WIDTH + FIDW + DCW + 32;
    localparam integer IC_RSP_BITS = GEN_WIDTH + FIDW + DCW + 32*FETCH_WIDTH;
    localparam integer IF_REQ_BITS = IF_ID_WIDTH + 32;
    localparam integer IF_RSP_BITS = IF_ID_WIDTH + 32;
    localparam integer SETS = ICACHE_SIZE_BYTES/(ICACHE_WAYS*ICACHE_LINE_BYTES);
    localparam integer LINE_BITS = ICACHE_LINE_BYTES*8;
    localparam integer LINE_WORDS = ICACHE_LINE_BYTES/4;
    localparam integer OFFSET_BITS = $clog2(ICACHE_LINE_BYTES);
    localparam integer SET_BITS = $clog2(SETS);
    localparam integer SET_WIDTH = (SETS > 1) ? SET_BITS : 1;
    localparam integer WAY_WIDTH = (ICACHE_WAYS > 1) ? $clog2(ICACHE_WAYS) : 1;
    localparam integer TAG_WIDTH = 32-OFFSET_BITS-SET_BITS;
    localparam integer FCW = $clog2(LINE_WORDS+1);

    logic [SETS*ICACHE_WAYS-1:0] line_valid; // 所有 Cache Line 的有效位
    logic [WAY_WIDTH-1:0] replace_way [0:SETS-1]; // 每个 Set 有一个替换指针
    wire [ICACHE_WAYS*LINE_BITS-1:0] ram_data; // 这是所有 Way 的 Data RAM 输出拼接起来的结果

    // 拆解 CPU 请求，计算 Tag、Set、Word
    wire [31:0] req_addr = ic_req_payload[31:0];
    wire [DCW-1:0] req_count = ic_req_payload[32 +: DCW];
    wire [FIDW-1:0] req_id = ic_req_payload[32+DCW +: FIDW];
    wire [GEN_WIDTH-1:0] req_gen = ic_req_payload[32+DCW+FIDW +: GEN_WIDTH];
    wire [SET_WIDTH-1:0] req_set = SET_WIDTH'((req_addr >> OFFSET_BITS) & (SETS-1));
    wire [TAG_WIDTH-1:0] req_tag = TAG_WIDTH'(req_addr >> (OFFSET_BITS+SET_BITS));
    wire [IF_ID_WIDTH-1:0] req_word = req_addr[2 +: IF_ID_WIDTH];

    logic hit_found, invalid_found;
    logic [WAY_WIDTH-1:0] hit_way, victim_way;

    // Hit 请求的流水线寄存器
    logic hit_pending; // 上一个周期是否接受了 Hit 请求
    logic [WAY_WIDTH-1:0] hit_way_q; // 上一个请求命中了哪个 Way
    logic [IF_ID_WIDTH-1:0] hit_word_q; // 从 Cache Line 的哪个 word 开始读取
    logic [GEN_WIDTH-1:0] hit_gen_q; // 请求的 Generation
    logic [FIDW-1:0] hit_id_q; // 请求的 Fetch ID
    logic [DCW-1:0] hit_count_q; // 请求需要多少条指令

    // Miss / Refill 的状态
    // fill_busy	当前是否正在执行一次 Cache Line 填充
    // fill_installed	Cache Line 是否已经写入 Cache
    // waiter_valid	是否存在等待这次填充结果的前端请求
    logic fill_busy, fill_installed, waiter_valid;
    // 正在填充的 line 的信息
    logic [31:0] fill_addr;
    logic [SET_WIDTH-1:0] fill_set;
    logic [WAY_WIDTH-1:0] fill_way;
    // 发送计数器和临时数据
    logic [FCW-1:0] sent_count;
    logic [LINE_WORDS-1:0] word_valid; // 第 i 个 word 是否 valid
    logic write_line; // 是否写入整个缓存行到 SRAM
    logic [LINE_BITS-1:0] fill_data;
    // 等待请求的信息
    logic [GEN_WIDTH-1:0] waiter_gen;
    logic [FIDW-1:0] waiter_id;
    logic [DCW-1:0] waiter_count;
    logic [IF_ID_WIDTH-1:0] waiter_word;

    // 最终要返回给 CPU 的指令
    logic [32*FETCH_WIDTH-1:0] rsp_insts;

    wire same_fill = (req_addr >> OFFSET_BITS) == (fill_addr >> OFFSET_BITS);

    wire request_fire = ic_req_valid && ic_req_ready;
    wire hit_fire = request_fire && hit_found;

    // fill_capture 表示存在一个新的 miss 分配
    wire [6:0] fill_capture;
    (* keep_hierarchy, keep *) signal_fanout #(.BRANCHES(7)) distribute_fill_capture (
        request_fire && !hit_found && !fill_busy, fill_capture);

    // 从首次 miss 的请求字开始，按行内字编号自然回绕。
    wire [IF_ID_WIDTH-1:0] first_word = fill_addr[2 +: IF_ID_WIDTH];
    wire [IF_ID_WIDTH-1:0] send_word = first_word + sent_count[IF_ID_WIDTH-1:0];
    wire waiter_ready = word_valid[waiter_word] &&
        (waiter_count == 1 || word_valid[waiter_word + 1'b1]);
    wire fill_response = fill_busy && waiter_valid && waiter_ready && !hit_pending;
    // if_rsp_payload 中的 word 编号
    wire [IF_ID_WIDTH-1:0] return_word = if_rsp_payload[32 +: IF_ID_WIDTH];
    // 是否接收存储器数据
    wire fill_receive = if_rsp_valid && fill_busy && !fill_installed;

    wire [SETS-1:0] set_select; // one-hot 编码的 set 值
    for (genvar set_id = 0; set_id < SETS; set_id = set_id+1) begin : g_set_decode
        assign set_select[set_id] = req_set == SET_WIDTH'(set_id);
        always_ff @(posedge clock) begin
            if (reset) replace_way[set_id] <= 0;
            else if (write_line && fill_set == SET_WIDTH'(set_id))
                replace_way[set_id] <= (fill_way == WAY_WIDTH'(ICACHE_WAYS-1)) ?
                    0 : fill_way + 1'b1;
        end
    end

    // 每一路对应的 set 是否有效，是否命中正确的 tag
    wire [ICACHE_WAYS-1:0] way_hit, way_valid;
    for (genvar way = 0; way < ICACHE_WAYS; way = way+1) begin : g_tag_read
        wire [SETS-1:0] valids;
        wire [TAG_WIDTH-1:0] selected_tag;
        // tag 的 ram
        payload_ram #(.DEPTH(SETS), .WIDTH(TAG_WIDTH)) tags (
            .clock(clock), .reset(reset),
            .write_valid(write_line && fill_way==WAY_WIDTH'(way)),
            .write_addr(fill_set),
            .write_data(TAG_WIDTH'(fill_addr >> (OFFSET_BITS+SET_BITS))),
            .read_addr(req_set),
            .read_data(selected_tag));
        for (genvar set_id = 0; set_id < SETS; set_id = set_id+1) begin : g_match
            assign valids[set_id] = set_select[set_id] && line_valid[set_id*ICACHE_WAYS+way];
        end
        assign way_valid[way] = |valids;
        assign way_hit[way] = way_valid[way] && selected_tag==req_tag;
    end
    
    // 得到这一个 set 对应的 replace 路
    wire [WAY_WIDTH-1:0] selected_replace;
    logic [WAY_WIDTH-1:0] replacement;
    always_comb begin
        replacement = 0;
        for (int set_id = 0; set_id < SETS; set_id = set_id+1)
            replacement = replacement | (replace_way[set_id] & {WAY_WIDTH{set_select[set_id]}});
    end
    assign selected_replace = replacement;

    always_comb begin
        // 初始化
        hit_found = 0; // 是否找到了 hit 的 way
        hit_way = 0; // 哪个 way hit 了
        invalid_found = 0; // 是否有 invalid 的 way
        victim_way = selected_replace; // 牺牲的 way，默认 round-robin
        for (int way = 0; way < ICACHE_WAYS; way = way + 1) begin
            if (!hit_found && way_hit[way]) begin
                hit_found = 1;
                hit_way = WAY_WIDTH'(way);
            end
            if (!invalid_found && !way_valid[way]) begin
                invalid_found = 1;
                victim_way = WAY_WIDTH'(way);
            end
        end

        // 是否准备好接收取指请求
        ic_req_ready = !reset && !write_line && // 由于只有一个口，不能正在写缓存行 
            req_addr[31:28] == 0 && 
            (hit_found || // 1. 如果 hit 就可以接收（可以 Hit under Miss）
             !fill_busy || // 2. 没有正在进行的 fill，miss 也可以接受
             (same_fill && !fill_installed // 3. 如果正好是当前正在填充的 Cache Line
                && (!waiter_valid || fill_response || fetch_redirect_valid))); // 等待槽可用

        // 组装最终返回给 cpu 的指令
        rsp_insts = 0;
        for (int lane=0; lane<FETCH_WIDTH; lane=lane+1) begin
            if (hit_pending && lane < hit_count_q) // hit 响应
                rsp_insts[lane*32 +: 32] = ram_data[int'(hit_way_q)*LINE_BITS+(int'(hit_word_q)+lane)*32 +: 32];
            else if (fill_response && lane < waiter_count) // miss 响应
                rsp_insts[lane*32 +: 32] = fill_data[(int'(waiter_word)+lane)*32 +: 32];
        end

        // 是否返回 fetch 的指令数据
        ic_rsp_valid = !reset && (hit_pending || fill_response);
        if (hit_pending) // hit 
            ic_rsp_payload = {hit_gen_q, hit_id_q, hit_count_q, rsp_insts};
        else // miss 的 fill
            ic_rsp_payload = {waiter_gen, waiter_id, waiter_count, rsp_insts};
    end

    assign if_req_valid = !reset && fill_busy && // 存在 refill 任务
         sent_count < FCW'(LINE_WORDS); // 还没有发送完所有请求
    assign if_req_payload = {send_word, fill_addr[31:OFFSET_BITS], send_word, 2'b00};

    generate
        for (genvar way = 0; way < ICACHE_WAYS; way = way + 1) begin : data_way
            wire writing = write_line && fill_way == WAY_WIDTH'(way); // 是否写入
            sram_fakeram #(
                .DEPTH(SETS),
                .WIDTH(LINE_BITS) // 一次存储一个缓存行
            ) data_ram (
                .clk(clock),
                .en(writing || (hit_fire && hit_way == WAY_WIDTH'(way))), // 是否启用
                .we(writing),
                .wmask(1'b1), // 完整写入一个缓存行
                .addr(writing ? fill_set : req_set),
                .wdata(fill_data),
                .rdata(ram_data[way*LINE_BITS +: LINE_BITS])
            );
        end
    endgenerate

    always_ff @(posedge clock) begin
        if (reset) begin
            line_valid <= 0;
            hit_pending <= 0;
            fill_busy <= 0;
            fill_installed <= 0;
            waiter_valid <= 0;
            sent_count <= 0;
            write_line <= 0;
        end else begin
            // 回包有序，首字的前一个字是本次回填的最后一个字。
            write_line <= fill_receive && return_word == first_word - 1'b1;

            if (fetch_redirect_valid || fill_response) waiter_valid <= 0;

            // 处理 hit 请求
            hit_pending <= hit_fire;
            if (hit_fire) begin
                hit_way_q <= hit_way;
                hit_word_q <= req_word;
                hit_gen_q <= req_gen;
                hit_id_q <= req_id;
                hit_count_q <= req_count;
            end

            // 处理 miss 请求
            if (request_fire && !hit_found) begin
                waiter_valid <= 1;
                waiter_gen <= req_gen;
                waiter_id <= req_id;
                waiter_count <= req_count;
                waiter_word <= req_word;
            end

            // fill_caputre 表示成功接受了一个 Miss，并且当前没有其他 Refill
            if (fill_capture[0]) begin // 初始化信号
                fill_busy<=1; fill_installed<=0;
                word_valid <= 0;
            end
            // 保存首次 miss 地址，后续同一行的请求不改变回填顺序。
            if (fill_capture[1]) fill_addr[15:0]<=req_addr[15:0];
            if (fill_capture[2]) fill_addr[31:16]<=req_addr[31:16];
            if (fill_capture[3]) fill_set<=req_set; // line 对应的 set
            if (fill_capture[4]) fill_way<=victim_way; // line 要存的 way
            if (fill_capture[5]) sent_count<=0; // 初始化 send_count
            if (fill_capture[6]) // 把 victim 标记为无效
                line_valid[int'(req_set)*ICACHE_WAYS+int'(victim_way)]<=0;

            // IF 接口 fire 后增加 send_count
            if (if_req_valid && if_req_ready) sent_count <= sent_count + 1'b1;

            if (fill_receive) begin // 接收存储器数据
                word_valid[return_word] <= 1;
                fill_data[int'(return_word)*32 +: 32] <= if_rsp_payload[31:0];
            end

            if (write_line) begin // 安装 cache_line
                fill_installed <= 1;
                line_valid[int'(fill_set)*ICACHE_WAYS+int'(fill_way)] <= 1;
            end

            if (fill_busy && fill_installed // 缓存行安装完毕
                && (!waiter_valid || fetch_redirect_valid || fill_response)) // ... 而且不需要保留这个请求
                fill_busy <= 0; // 结束 refill 任务
        end
    end
endmodule
