// Blocking, set-associative write-back cache. Load hits accept one word per cycle;
// a miss transfers a complete line through the pipelined AXI bridge.
/* 两路组相连
 * Write back
 * Write allocate
 * LRU 替换策略
 * Critical Word First, Early Restart
 * Hit under miss
 */
module dcache #(
    parameter integer SIZE_BYTES = 16384,
    parameter integer WAYS = 2,
    parameter integer LINE_BYTES = 128,
    parameter integer LQ_DEPTH = 12,
    parameter integer GEN_WIDTH = 16
) (
    input wire clock, reset,
    input wire ld_req_valid,
    output wire ld_req_ready,
    /*
     * ld_req_payload[51:0]：Load 请求
     * gen [51:36]：请求代际编号
     * id  [35:32]：Load Queue 中的下标
     * addr[31: 0]：按 word 对齐的访存地址
     */
    input wire [LD_BITS-1:0] ld_req_payload,
    output wire ld_rsp_valid,
    /*
     * ld_rsp_payload[51:0]：Load 响应
     * gen [51:36]：原请求的代际编号
     * id  [35:32]：原请求的 Load Queue 下标
     * data[31: 0]：读取到的 32 位数据
     */
    output wire [LD_BITS-1:0] ld_rsp_payload,

    input wire st_req_valid,
    output wire st_req_ready,
    /*
     * st_req_payload[67:0]：Store 请求
     * addr[67:36]：按 word 对齐的写入地址
     * data[35: 4]：要写入的 32 位数据
     * mask[ 3: 0]：字节写入掩码
     */
    input wire [67:0] st_req_payload,
    output wire st_rsp_valid, // 只返回 valid

    // To axi_bridge
    output wire mem_ld_req_valid,
    input wire mem_ld_req_ready,
    /*
     * mem_ld_req_payload[52:0]：内存读取请求
     * gen [52:37]：代际编号
     * word[36:32]：缓存行内的 word 下标
     * addr[31: 0]：内存读取地址
     */
    output wire [MEM_LD_BITS-1:0] mem_ld_req_payload,
    input wire mem_ld_rsp_valid,
    /*
     * mem_ld_rsp_payload[52:0]：内存读取响应
     * gen [52:37]：代际编号
     * word[36:32]：缓存行内的 word 下标
     * data[31: 0]：读取的数据
     */
    input wire [MEM_LD_BITS-1:0] mem_ld_rsp_payload,
    output wire mem_st_req_valid,
    input wire mem_st_req_ready,
    output wire [67:0] mem_st_req_payload,
    input wire mem_st_rsp_valid
);
    localparam integer LIDW = (LQ_DEPTH > 1) ? $clog2(LQ_DEPTH) : 1;
    localparam integer WORDS = LINE_BYTES / 4;
    localparam integer WORD_W = (WORDS > 1) ? $clog2(WORDS) : 1;
    localparam integer LD_BITS = GEN_WIDTH + LIDW + 32;
    localparam integer MEM_LD_BITS = GEN_WIDTH + WORD_W + 32;
    localparam integer SETS = SIZE_BYTES / (WAYS * LINE_BYTES);
    localparam integer LINES = SETS * WAYS;
    localparam integer LINE_W = (LINES > 1) ? $clog2(LINES) : 1;
    localparam integer WAY_W = (WAYS > 1) ? $clog2(WAYS) : 1;
    localparam integer SET_W = (SETS > 1) ? $clog2(SETS) : 1;
    localparam integer OFFSET_W = $clog2(LINE_BYTES);
    localparam integer INDEX_BITS = $clog2(SETS);
    localparam integer TAG_W = 32 - OFFSET_W - INDEX_BITS;
    localparam integer LINE_BITS = LINE_BYTES * 8;
    localparam integer COUNT_W = $clog2(WORDS + 1);

    localparam [3:0]
        IDLE       = 0, // 等待 LSU 发来的请求
        VICTIM     = 1, // 必要时额外读取被替换的完整缓存行
        WRITEBACK  = 2, // 将被替换的脏缓存行逐 word 写回内存
        WRITE_WAIT = 3, // 等待尚未完成的内存写入
        REFILL     = 4, // 从内存读取新的缓存行
        INSTALL    = 5, // 安装新缓存行的 Tag、Valid、Dirty
        IO_SEND    = 7, // 直接发送非 RAM Store 请求
        IO_WAIT    = 8, // 等待非 RAM Store 完成
        PROBE      = 9; //  根据 SRAM 读出的 Tag 判断是否命中
    (* keep *) reg [3:0] state;

    reg [LINES-1:0] valid, dirty; // 每个缓存行的 valid 和 dirty
    reg [WAY_W-1:0] replace_way [0:SETS-1];

    // 当前请求寄存器
    reg [31:0] request_addr, request_data;
    reg [3:0] request_mask;
    reg [GEN_WIDTH+LIDW-1:0] request_identity;
    reg request_store, probe_partial, store_pending;

    // 写回与 Victim 寄存器
    reg wb_had_prior;
    reg [5:0] wb_outstanding;
    reg [WAY_W-1:0] victim_way;
    reg [TAG_W-1:0] victim_tag;
    reg [LINE_BITS-1:0] victim_data;
    reg [COUNT_W-1:0] sent_count;
    reg [WORD_W-1:0] received_count;

    // 所有 way 的 Tag SRAM 和 Data SRAM 的读取结果
    wire [WAYS*TAG_W-1:0] tag_rdata;
    wire [WAYS*LINE_BITS-1:0] way_rdata;

    // 当前请求的信息
    wire [SET_W-1:0] request_set = SET_W'((request_addr >> OFFSET_W) & (SETS-1));
    wire [WORD_W-1:0] request_word = request_addr[2 +: WORD_W];

    // 从请求字开始按序回填，行内距离按 WORDS 回绕。
    wire [WORD_W-1:0] response_word = mem_ld_rsp_payload[32 +: WORD_W];
    wire refill_write = state == REFILL && mem_ld_rsp_valid;
    wire critical_response = refill_write && received_count == 0 && !request_store;
    reg refill_hit_pending;
    reg [LD_BITS-1:0] refill_hit_response;
    wire [WORD_W-1:0] refill_load_word = ld_req_payload[2 +: WORD_W];
    wire [WORD_W-1:0] refill_distance = refill_load_word - request_word;
    wire refill_load_ready = state == REFILL && refill_distance < received_count &&
        ld_req_payload[31:OFFSET_W] == request_addr[31:OFFSET_W];
    wire refill_load_fire = ld_req_valid && refill_load_ready;

    // 回填空拍可以探测另一笔 Load，未命中时等当前行安装后重试。
    localparam [1:0] HUM_IDLE = 0, HUM_PROBE = 1, HUM_RETRY = 2, HUM_HOLD = 3;
    reg [1:0] hum_state;
    reg [LD_BITS-1:0] hum_request;
    wire hum_probe = hum_state == HUM_PROBE;
    wire hum_can_read = state == REFILL && !mem_ld_rsp_valid &&
        hum_state == HUM_IDLE && !refill_load_ready;
    wire hum_accept = ld_req_valid && hum_can_read;
    wire replay_hum = hum_state == HUM_RETRY && state == IDLE;

    wire [1:0] lookup_store_select;
    (* keep_hierarchy, keep *) signal_fanout #(.BRANCHES(2))
        distribute_lookup_store(st_req_valid && !replay_hum && state!=REFILL, lookup_store_select);
    wire [31:0] lookup_addr;
    for (genvar half=0; half<2; half=half+1) begin : g_lookup_addr
        assign lookup_addr[half*16 +: 16] = lookup_store_select[half] ?
            st_req_payload[36+half*16 +: 16] : replay_hum ?
            hum_request[half*16 +: 16] : ld_req_payload[half*16 +: 16];
    end
    wire [SET_W-1:0] lookup_set = SET_W'((lookup_addr >> OFFSET_W) & (SETS-1));

    wire ram_address = lookup_addr[31:28] == 0;

    // 普通查询和 miss 期间的探测共用 SRAM 读结果，原 miss 地址保持不变。
    wire [31:0] probe_addr = hum_probe ? hum_request[31:0] : request_addr;
    wire [SET_W-1:0] probe_set = SET_W'((probe_addr >> OFFSET_W) & (SETS-1));
    wire [WORD_W-1:0] probe_word = probe_addr[2 +: WORD_W];
    localparam integer META_LOW_W = (SET_W<4) ? SET_W : 4;
    localparam integer META_WORDS = 2**META_LOW_W;
    localparam integer META_GROUPS = (SETS+META_WORDS-1)/META_WORDS;
    wire [WAYS-1:0] probe_valid, probe_dirty;
    generate
    begin : g_metadata_read
        wire [SET_W-1:0] addr;
        (* keep_hierarchy, keep *) signal_buffer #(.WIDTH(SET_W)) isolate_address(probe_set, addr);
        wire [META_WORDS-1:0] low_decode;
        wire [META_GROUPS*META_WORDS-1:0] group_decode;
        wire [2*WAYS-1:0] group_data [0:META_GROUPS-1];
        reg [2*WAYS-1:0] data;
        for (genvar low=0; low<META_WORDS; low=low+1) begin : g_low
            assign low_decode[low] = addr[META_LOW_W-1:0] == META_LOW_W'(low);
        end
        (* keep_hierarchy, keep *) signal_fanout #(.WIDTH(META_WORDS), .BRANCHES(META_GROUPS))
            distribute_low(low_decode, group_decode);
        for (genvar group=0; group<META_GROUPS; group=group+1) begin : g_group
            reg [2*WAYS-1:0] selected;
            always @* begin
                selected = 0;
                for (integer way=0; way<WAYS; way=way+1)
                    for (integer low=0; low<META_WORDS; low=low+1)
                        if (group*META_WORDS+low < SETS) begin
                            selected[way] = selected[way] |
                                (valid[way*SETS+group*META_WORDS+low] & group_decode[group*META_WORDS+low]);
                            selected[WAYS+way] = selected[WAYS+way] |
                                (dirty[way*SETS+group*META_WORDS+low] & group_decode[group*META_WORDS+low]);
                        end
            end
            assign group_data[group] = selected & {2*WAYS{(addr >> META_LOW_W) == SET_W'(group)}};
        end
        always @* begin
            data = 0;
            for (integer group=0; group<META_GROUPS; group=group+1) data = data | group_data[group];
        end
        assign {probe_dirty, probe_valid} = data;
    end
    endgenerate

    reg lookup_hit, invalid_found;
    reg [WAY_W-1:0] hit_way, replacement_way;
    always @* begin
        lookup_hit = 0;
        hit_way = 0;
        invalid_found = 0;
        replacement_way = replace_way[request_set];
        for (integer way = 0; way < WAYS; way = way+1) begin
            if (!lookup_hit && probe_valid[way] &&
                tag_rdata[way*TAG_W +: TAG_W] == probe_addr[31 -: TAG_W]) begin
                lookup_hit = 1;
                hit_way = WAY_W'(way);
            end
            if (!invalid_found && !probe_valid[way]) begin
                invalid_found = 1;
                replacement_way = WAY_W'(way);
            end
        end
    end

    wire hit_load = state == PROBE && lookup_hit && !request_store;
    wire hit_store = state == PROBE && lookup_hit && request_store;

    wire [WAYS*32-1:0] probe_words;
    wire [WAYS*8*WORD_W-1:0] probe_word_select;
    wire [2*WAY_W-1:0] probe_way_select;
    wire [31:0] hit_word;
    (* keep_hierarchy, keep *) signal_fanout #(.WIDTH(WORD_W), .BRANCHES(WAYS*8))
        distribute_probe_word(probe_word, probe_word_select);
    (* keep_hierarchy, keep *) signal_fanout #(.WIDTH(WAY_W), .BRANCHES(2))
        distribute_probe_way(hit_way, probe_way_select);
    for (genvar w=0; w<WAYS; w=w+1) begin : g_probe_word
        for (genvar part=0; part<8; part=part+1) begin : g_part
            wire [WORD_W-1:0] word_index = probe_word_select[(w*8+part)*WORD_W +: WORD_W];
            assign probe_words[w*32+part*4 +: 4] = way_rdata[w*LINE_BITS+32*word_index+part*4 +: 4];
        end
    end
    for (genvar h=0; h<2; h=h+1) begin : g_hit_word
        wire [WAY_W-1:0] way_index = probe_way_select[h*WAY_W +: WAY_W];
        assign hit_word[h*16 +: 16] = probe_words[32*way_index+h*16 +: 16];
    end

    wire store_can_probe = hit_store &&
        lookup_addr[2 +: WORD_W] != request_word;
    wire probe_ready = (state == IDLE && !replay_hum) || hit_load || store_can_probe;
    assign st_req_ready = probe_ready;
    assign ld_req_ready = (probe_ready && !st_req_valid) || refill_load_ready || hum_can_read;
    wire accept_store = st_req_valid && st_req_ready;
    wire accept = replay_hum || (probe_ready && (st_req_valid || ld_req_valid));

    wire [6:0] accept_capture;
    (* keep_hierarchy, keep *) signal_fanout #(.BRANCHES(7))
        distribute_accept(accept, accept_capture);

    for (genvar half=0; half<2; half=half+1) begin : g_request_capture
        always @(posedge clock) begin
            if (accept_capture[half]) request_addr[half*16 +: 16] <= lookup_addr[half*16 +: 16];
            if (accept_capture[2+half]) request_data[half*16 +: 16] <= st_req_payload[4+half*16 +: 16];
        end
    end
    always @(posedge clock) begin
        if (accept_capture[4]) request_mask <= st_req_payload[3:0];
        if (accept_capture[5]) request_identity <= replay_hum ? hum_request[LD_BITS-1:32] : ld_req_payload[LD_BITS-1:32];
        if (accept_capture[6]) request_store <= accept_store;
    end

    wire primary_response = hit_load || critical_response || refill_hit_pending;
    wire hum_response = !primary_response && (hum_state == HUM_HOLD || (hum_probe && lookup_hit));

    assign ld_rsp_valid = primary_response || hum_response;
    localparam integer RESPONSE_GROUPS = (LD_BITS+15)/16;
    wire [RESPONSE_GROUPS-1:0] hum_response_choice;
    wire [LD_BITS-1:0] hum_payload = hum_state == HUM_HOLD ?
        hum_request : {hum_request[LD_BITS-1:32], hit_word};
    wire [LD_BITS-1:0] primary_payload =
        critical_response ? {request_identity, mem_ld_rsp_payload[31:0]} :
        state == PROBE ? {request_identity, hit_word} : refill_hit_response;
    (* keep_hierarchy, keep *) signal_fanout #(.BRANCHES(RESPONSE_GROUPS))
        distribute_hum_response(hum_response, hum_response_choice);
    for (genvar chunk=0; chunk<RESPONSE_GROUPS; chunk=chunk+1) begin : g_response_payload
        localparam integer BASE = chunk*16;
        localparam integer BITS = (LD_BITS-BASE>16) ? 16 : LD_BITS-BASE;
        assign ld_rsp_payload[BASE +: BITS] = hum_response_choice[chunk] ?
            hum_payload[BASE +: BITS] : primary_payload[BASE +: BITS];
    end
    assign st_rsp_valid = hit_store || store_pending;

    wire read_all_ways = (accept || hum_accept) && ram_address;
    wire tag_en = read_all_ways || state == INSTALL;
    wire [SET_W-1:0] tag_addr = state == INSTALL ? request_set : lookup_set;

    wire probe_miss = state == PROBE && !lookup_hit;
    wire reread_victim = probe_miss && probe_partial;
    wire ram_we = hit_store || refill_write || (state == INSTALL && request_store);
    wire ram_en = read_all_ways || reread_victim || ram_we;
    wire [WAY_W-1:0] ram_way = hit_store ? hit_way : reread_victim ? replacement_way : victim_way;
    reg [LINE_BYTES-1:0] ram_mask;
    always @* begin
        ram_mask = 0;
        if (refill_write) ram_mask[4*response_word +: 4] = 4'b1111;
        else if (ram_we) ram_mask[4*request_word +: 4] = request_mask;
    end

    localparam integer BANK_CONTROL_BITS = 3+WAY_W;
    wire [WAYS*WORDS*BANK_CONTROL_BITS-1:0] bank_control;
    wire [WAYS*WORDS*SET_W-1:0] bank_address, bank_read_address;
    wire [WAYS*WORDS-1:0] bank_saved_read;
    (* keep_hierarchy, keep *) signal_fanout #(.BRANCHES(WAYS*WORDS))
        distribute_bank_saved_read(reread_victim, bank_saved_read);
    (* keep_hierarchy, keep *) signal_fanout #(.WIDTH(SET_W), .BRANCHES(WAYS*WORDS))
        distribute_bank_read_address(lookup_set, bank_read_address);
    (* keep_hierarchy, keep *) signal_fanout #(.WIDTH(BANK_CONTROL_BITS), .BRANCHES(WAYS*WORDS))
        distribute_bank_control({ram_way, read_all_ways, ram_we, ram_en}, bank_control);
    (* keep_hierarchy, keep *) signal_fanout #(.WIDTH(SET_W), .BRANCHES(WAYS*WORDS))
        distribute_bank_address(request_set, bank_address);

    wire [WORDS*32-1:0] bank_wdata;
    wire [WORDS*32-1:0] store_word_data, refill_word_data;
    wire [WORDS*2-1:0] refill_select;
    (* keep_hierarchy, keep *) signal_fanout #(.WIDTH(32), .BRANCHES(WORDS))
        distribute_store_data(request_data, store_word_data);
    (* keep_hierarchy, keep *) signal_fanout #(.WIDTH(32), .BRANCHES(WORDS))
        distribute_refill_data(mem_ld_rsp_payload[31:0], refill_word_data);
    (* keep_hierarchy, keep *) signal_fanout #(.BRANCHES(WORDS*2))
        distribute_refill_select(state==REFILL, refill_select);
    for (genvar word=0; word<WORDS; word=word+1) begin : g_write_data
        for (genvar h=0; h<2; h=h+1) begin : g_half
            assign bank_wdata[word*32+h*16 +: 16] = refill_select[word*2+h] ?
                refill_word_data[word*32+h*16 +: 16] : store_word_data[word*32+h*16 +: 16];
        end
    end

    for (genvar way = 0; way < WAYS; way = way+1) begin : g_way
        wire tag_selected = read_all_ways || (victim_way == WAY_W'(way));
        sram_fakeram #(.DEPTH(SETS), .WIDTH(TAG_W)) tag_ram (
            .clk(clock), .en(tag_en && tag_selected),
            .we(state == INSTALL && victim_way == WAY_W'(way)), .wmask(1'b1),
            .addr(tag_addr), .wdata(request_addr[31 -: TAG_W]),
            .rdata(tag_rdata[way*TAG_W +: TAG_W]));
        for (genvar word = 0; word < WORDS; word = word+1) begin : g_data_word
            localparam integer BANK = way*WORDS+word;
            wire local_en = bank_control[BANK*BANK_CONTROL_BITS];
            wire local_we = bank_control[BANK*BANK_CONTROL_BITS+1];
            wire local_read = bank_control[BANK*BANK_CONTROL_BITS+2];
            wire [WAY_W-1:0] local_way = bank_control[BANK*BANK_CONTROL_BITS+3 +: WAY_W];
            wire bank_en, bank_we;
            wire [SET_W-1:0] bank_addr;
            begin : g_overlap
                wire writes_word = local_we && (|ram_mask[word*4 +: 4]);
                wire reads_bank = local_read && !writes_word;
                assign bank_we = writes_word && local_way==WAY_W'(way);
                (* keep_hierarchy, keep *) cache_group_mask #(.WIDTH(1)) enable_mask (
                    .data(local_en), .enable(reads_bank ||
                        (local_way==WAY_W'(way) && (writes_word || (!local_we && !local_read)))),
                    .masked(bank_en));
                assign bank_addr = (writes_word || bank_saved_read[BANK]) ?
                    bank_address[BANK*SET_W +: SET_W] : bank_read_address[BANK*SET_W +: SET_W];
            end
            sram_fakeram #(.DEPTH(SETS), .WIDTH(32), .WRITE_GRANULARITY(8)) data_ram (
                .clk(clock), .en(bank_en), .we(bank_we), .wmask(ram_mask[word*4 +: 4]),
                .addr(bank_addr), .wdata(bank_wdata[word*32 +: 32]),
                .rdata(way_rdata[way*LINE_BITS+word*32 +: 32]));
        end
    end

    localparam integer VICTIM_GROUPS = (LINE_BITS+15)/16;
    wire [WAY_W:0] victim_capture = {state==VICTIM ? victim_way : replacement_way,
        (state == VICTIM || probe_miss)};
    wire [(VICTIM_GROUPS+1)*(WAY_W+1)-1:0] victim_control;
    (* keep_hierarchy, keep *) signal_fanout #(.WIDTH(WAY_W+1), .BRANCHES(VICTIM_GROUPS+1))
        distribute_victim_capture(victim_capture, victim_control);
    for (genvar g=0; g<VICTIM_GROUPS; g=g+1) begin : g_victim_capture
        localparam integer FIRST = 16*g;
        localparam integer BITS = (LINE_BITS-FIRST<16) ? LINE_BITS-FIRST : 16;
        wire [WAY_W-1:0] capture_way = victim_control[g*(WAY_W+1)+1 +: WAY_W];
        always @(posedge clock)
            if (victim_control[g*(WAY_W+1)])
                victim_data[FIRST +: BITS] <= way_rdata[capture_way*LINE_BITS+FIRST +: BITS];
            else if (refill_write && response_word == WORD_W'(FIRST/32))
                victim_data[FIRST +: BITS] <= mem_ld_rsp_payload[FIRST%32 +: BITS];
    end
    wire [WAY_W-1:0] capture_tag_way = victim_control[VICTIM_GROUPS*(WAY_W+1)+1 +: WAY_W];
    always @(posedge clock)
        if (victim_control[VICTIM_GROUPS*(WAY_W+1)] && state!=VICTIM)
            victim_tag <= tag_rdata[capture_tag_way*TAG_W +: TAG_W];

    // 写回和回填互斥，共用缓存行的读端口。
    wire [WORD_W-1:0] buffer_index = state == WRITEBACK ? WORD_W'(sent_count) : refill_load_word;
    wire [8*WORD_W-1:0] buffer_word_select;
    wire [31:0] buffer_word;
    (* keep_hierarchy, keep *) signal_fanout #(.WIDTH(WORD_W), .BRANCHES(8))
        distribute_buffer_word(buffer_index, buffer_word_select);
    for (genvar part=0; part<8; part=part+1) begin : g_victim_word
        wire [WORD_W-1:0] index = buffer_word_select[part*WORD_W +: WORD_W];
        assign buffer_word[part*4 +: 4] = victim_data[32*index+part*4 +: 4];
    end

    wire [WORD_W-1:0] refill_index = request_word + WORD_W'(sent_count);

    assign mem_ld_req_valid = state == REFILL && sent_count < COUNT_W'(WORDS);
    assign mem_ld_req_payload = {request_identity[GEN_WIDTH+LIDW-1 -: GEN_WIDTH],
        refill_index, request_addr[31:OFFSET_W], refill_index, 2'b00};
    assign mem_st_req_valid = (state == WRITEBACK && sent_count < COUNT_W'(WORDS)) ||
        (state == IO_SEND && wb_outstanding == 0);

    assign mem_st_req_payload = state == IO_SEND ?
        {request_addr, request_data, request_mask} :
        {((32'(victim_tag) << (OFFSET_W+INDEX_BITS)) |
          (32'(request_set) << OFFSET_W)) + 32'(4*sent_count),
         buffer_word, 4'b1111};
    wire read_fire = mem_ld_req_valid && mem_ld_req_ready;
    wire write_fire = mem_st_req_valid && mem_st_req_ready;

    wire wb_drained = (wb_outstanding == 0) || (wb_outstanding == 6'd1 && mem_st_rsp_valid);

    for (genvar s = 0; s < SETS; s = s+1) begin : g_replacement
        always @(posedge clock) begin
            if (reset) replace_way[s] <= 0;
            else if (state == INSTALL && request_set == SET_W'(s))
                replace_way[s] <= victim_way == WAY_W'(WAYS-1) ?
                    WAY_W'(0) : victim_way + 1'b1;
            else if (WAYS == 2 && (state == PROBE || hum_probe) && lookup_hit && probe_set == SET_W'(s))
                replace_way[s] <= hit_way ^ WAY_W'(1);
        end
    end

    localparam integer GROUP_SIZE = 16;
    localparam integer GROUPS = (LINES+GROUP_SIZE-1)/GROUP_SIZE;
    wire [LINE_W-1:0] install_line = LINE_W'(victim_way*SETS + 32'(request_set));
    wire [LINE_W-1:0] store_line = LINE_W'(hit_way*SETS + 32'(request_set));
    wire [LINE_W-1:0] replace_line = LINE_W'(replacement_way*SETS + 32'(request_set));
    wire [GROUPS-1:0] install_enable, store_enable;
    for (genvar group = 0; group < GROUPS; group = group+1) begin : g_control_group
        (* keep_hierarchy, keep *) cache_group_mask #(.WIDTH(1)) install_mask (
            .data(state == INSTALL), .enable((install_line >> 4) == group),
            .masked(install_enable[group]));
        (* keep_hierarchy, keep *) cache_group_mask #(.WIDTH(1)) store_mask (
            .data(hit_store), .enable((store_line >> 4) == group),
            .masked(store_enable[group]));
    end
    for (genvar s = 0; s < LINES; s = s+1) begin : g_control
        wire install_low = (install_line & LINE_W'(15)) == LINE_W'(s%GROUP_SIZE);
        wire store_low = (store_line & LINE_W'(15)) == LINE_W'(s%GROUP_SIZE);
        always @(posedge clock) begin
            if (reset) begin
                dirty[s] <= 0;
                valid[s] <= 0;
            end else begin
                // 替换期间该行无效，安装时直接覆盖 dirty。
                if (probe_miss && replace_line == LINE_W'(s)) valid[s] <= 0;
                if (store_enable[s/GROUP_SIZE] && store_low) dirty[s] <= 1;
                if (install_enable[s/GROUP_SIZE] && install_low) begin
                    dirty[s] <= request_store;
                    valid[s] <= 1;
                end
            end
        end
    end

    always @(posedge clock) begin
        if (reset) hum_state <= HUM_IDLE;
        else case (hum_state)
            HUM_IDLE: if (hum_accept) begin
                hum_request <= ld_req_payload;
                hum_state <= HUM_PROBE;
            end
            HUM_PROBE: begin
                if (!lookup_hit) hum_state <= HUM_RETRY;
                else if (primary_response) begin
                    // 已命中，无需重试，借用地址位暂存响应数据。
                    hum_request[31:0] <= hit_word;
                    hum_state <= HUM_HOLD;
                end else hum_state <= HUM_IDLE;
            end
            HUM_RETRY: if (replay_hum) hum_state <= HUM_IDLE;
            HUM_HOLD: if (hum_response) hum_state <= HUM_IDLE;
        endcase
    end

    always @(posedge clock) begin
        store_pending <= 0;
        refill_hit_pending <= refill_load_fire;
        if (refill_load_fire)
            refill_hit_response <= {ld_req_payload[LD_BITS-1:32], buffer_word};
        if (accept) probe_partial <= hit_store;
        if (reset) begin
            state <= IDLE; probe_partial <= 0;
            refill_hit_pending <= 0;
            store_pending <= 0;
            sent_count <= 0;
            received_count <= 0;
            wb_outstanding <= 0;
            wb_had_prior <= 0;
        end else begin
            case ({state == WRITEBACK && write_fire, mem_st_rsp_valid && state != IO_WAIT})
                2'b10: wb_outstanding <= wb_outstanding + 1'b1;
                2'b01: wb_outstanding <= wb_outstanding - 1'b1;
                default: begin end
            endcase
            case (state)
                IDLE, PROBE: begin
                    if (probe_miss) begin
                        victim_way <= replacement_way;
                        sent_count <= 0;
                        received_count <= 0;
                        wb_had_prior <= !wb_drained;
                        if (probe_valid[replacement_way] && probe_dirty[replacement_way])
                            state <= probe_partial ? VICTIM : WRITEBACK;
                        else
                            state <= wb_drained ? REFILL : WRITE_WAIT;
                    end else begin
                        state <= IDLE;
                        if (accept) begin
                            if (!ram_address) state <= IO_SEND;
                            else state <= PROBE;
                        end
                    end
                end
                VICTIM: state <= WRITEBACK;
                WRITEBACK: if (write_fire) begin
                    if (sent_count == COUNT_W'(WORDS-1)) begin
                        sent_count <= 0;
                        state <= wb_had_prior ? WRITE_WAIT : REFILL;
                    end else sent_count <= sent_count + 1'b1;
                end
                WRITE_WAIT: if (wb_drained) state <= REFILL;
                REFILL: begin
                    if (read_fire) sent_count <= sent_count + 1'b1;
                    if (mem_ld_rsp_valid) begin
                        received_count <= received_count + 1'b1;
                        if (received_count == WORD_W'(WORDS-1)) state <= INSTALL;
                    end
                end
                INSTALL: begin
                    if (request_store) store_pending <= 1;
                    state <= IDLE;
                end
                IO_SEND: if (write_fire) state <= IO_WAIT;
                IO_WAIT: if (mem_st_rsp_valid) begin
                    store_pending <= 1;
                    state <= IDLE;
                end
                default: state <= IDLE;
            endcase
        end
    end

endmodule

module cache_group_mask #(
    parameter integer WIDTH = 1
) (
    input wire [WIDTH-1:0] data,
    input wire enable,
    output wire [WIDTH-1:0] masked
);
    assign masked = data & {WIDTH{enable}};
endmodule
