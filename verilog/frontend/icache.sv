module icache #(
    parameter integer FETCH_WIDTH = 1,
    parameter integer FETCH_QUEUE_DEPTH = 16,
    parameter integer ICACHE_SIZE_BYTES = 1024,
    parameter integer ICACHE_WAYS = 2,
    parameter integer ICACHE_LINE_BYTES = 32,
    parameter integer GEN_WIDTH = 16
) (
    input logic clock, reset,
    input logic fetch_redirect_valid,
    input logic ic_req_valid,
    output logic ic_req_ready,
    input logic [IC_REQ_BITS-1:0] ic_req_payload,
    output logic ic_rsp_valid,
    output logic [IC_RSP_BITS-1:0] ic_rsp_payload,
    output logic if_req_valid,
    input logic if_req_ready,
    output logic [IF_REQ_BITS-1:0] if_req_payload,
    input logic if_rsp_valid,
    input logic [IF_RSP_BITS-1:0] if_rsp_payload
);
    localparam integer FIDW = (FETCH_QUEUE_DEPTH > 1) ? $clog2(FETCH_QUEUE_DEPTH) : 1;
    localparam integer DCW = $clog2(FETCH_WIDTH+1);
    localparam integer IF_ID_WIDTH = $clog2(ICACHE_LINE_BYTES/4);
    localparam integer IC_REQ_BITS = GEN_WIDTH + FIDW + DCW + 32;
    localparam integer IC_RSP_BITS = GEN_WIDTH + FIDW + DCW + 32*FETCH_WIDTH;
    localparam integer IF_REQ_BITS = GEN_WIDTH + IF_ID_WIDTH + 32;
    localparam integer IF_RSP_BITS = GEN_WIDTH + IF_ID_WIDTH + 32;
    localparam integer SETS = ICACHE_SIZE_BYTES/(ICACHE_WAYS*ICACHE_LINE_BYTES);
    localparam integer LINE_BITS = ICACHE_LINE_BYTES*8;
    localparam integer LINE_WORDS = ICACHE_LINE_BYTES/4;
    localparam integer OFFSET_BITS = $clog2(ICACHE_LINE_BYTES);
    localparam integer SET_BITS = $clog2(SETS);
    localparam integer SET_WIDTH = (SETS > 1) ? SET_BITS : 1;
    localparam integer WAY_WIDTH = (ICACHE_WAYS > 1) ? $clog2(ICACHE_WAYS) : 1;
    localparam integer TAG_WIDTH = 32-OFFSET_BITS-SET_BITS;
    localparam integer FCW = $clog2(LINE_WORDS+1);
    logic [SETS*ICACHE_WAYS-1:0] line_valid;
    logic [WAY_WIDTH-1:0] replace_way [0:SETS-1];
    wire [ICACHE_WAYS*LINE_BITS-1:0] ram_data;
    wire [31:0] req_addr = ic_req_payload[31:0];
    wire [DCW-1:0] req_count = ic_req_payload[32 +: DCW];
    wire [FIDW-1:0] req_id = ic_req_payload[32+DCW +: FIDW];
    wire [GEN_WIDTH-1:0] req_gen = ic_req_payload[32+DCW+FIDW +: GEN_WIDTH];
    wire [SET_WIDTH-1:0] req_set = SET_WIDTH'((req_addr >> OFFSET_BITS) & (SETS-1));
    wire [TAG_WIDTH-1:0] req_tag = TAG_WIDTH'(req_addr >> (OFFSET_BITS+SET_BITS));
    wire [IF_ID_WIDTH-1:0] req_word = req_addr[2 +: IF_ID_WIDTH];
    logic hit_found, invalid_found;
    logic [WAY_WIDTH-1:0] hit_way, victim_way;

    // A hit response occupies the SRAM read cycle following acceptance.
    logic hit_pending;
    logic [WAY_WIDTH-1:0] hit_way_q;
    logic [IF_ID_WIDTH-1:0] hit_word_q;
    logic [GEN_WIDTH-1:0] hit_gen_q;
    logic [FIDW-1:0] hit_id_q;
    logic [DCW-1:0] hit_count_q;

    // One physical refill, independent of its cancellable frontend waiter.
    logic fill_busy, fill_installed, waiter_valid;
    logic [31:0] fill_addr;
    logic [SET_WIDTH-1:0] fill_set;
    logic [WAY_WIDTH-1:0] fill_way;
    logic [GEN_WIDTH-1:0] fill_gen;
    logic [FCW-1:0] sent_count, received_count;
    logic [LINE_BITS-1:0] fill_data;
    logic [GEN_WIDTH-1:0] waiter_gen;
    logic [FIDW-1:0] waiter_id;
    logic [DCW-1:0] waiter_count;
    logic [IF_ID_WIDTH-1:0] waiter_word;
    logic [32*FETCH_WIDTH-1:0] rsp_insts;
    wire write_line = fill_busy && !fill_installed && received_count == FCW'(LINE_WORDS);
    wire same_fill = (req_addr >> OFFSET_BITS) == (fill_addr >> OFFSET_BITS);
    wire request_fire = ic_req_valid && ic_req_ready;
    wire hit_fire = request_fire && hit_found;
    // Miss allocation follows branch recovery on the same combinational path.
    // Bound each retained buffer to a small group of capture/reset bits.
    wire [7:0] fill_capture;
    (* keep_hierarchy, keep *) signal_fanout #(.BRANCHES(8)) distribute_fill_capture (
        request_fire && !hit_found && !fill_busy, fill_capture);
    wire [31:0] new_fill_addr=(req_addr >> OFFSET_BITS) << OFFSET_BITS;
    wire fill_response = fill_busy && fill_installed && waiter_valid && !hit_pending;
    wire [IF_ID_WIDTH-1:0] return_word = if_rsp_payload[32 +: IF_ID_WIDTH];
    wire [GEN_WIDTH-1:0] return_gen = if_rsp_payload[32+IF_ID_WIDTH +: GEN_WIDTH];

    wire [SETS-1:0] set_select;
    wire [ICACHE_WAYS-1:0] way_hit, way_valid;
    wire [WAY_WIDTH-1:0] selected_replace;
    logic [WAY_WIDTH-1:0] replacement;
    for (genvar set_id = 0; set_id < SETS; set_id = set_id+1) begin : g_set_decode
        assign set_select[set_id] = req_set == SET_WIDTH'(set_id);
        always_ff @(posedge clock) begin
            if (reset) replace_way[set_id] <= 0;
            else if (write_line && fill_set == SET_WIDTH'(set_id))
                replace_way[set_id] <= (fill_way == WAY_WIDTH'(ICACHE_WAYS-1)) ?
                    0 : fill_way + 1'b1;
        end
    end
    for (genvar way = 0; way < ICACHE_WAYS; way = way+1) begin : g_tag_read
        wire [SETS-1:0] valids;
        wire [TAG_WIDTH-1:0] selected_tag;
        payload_ram #(.DEPTH(SETS), .WIDTH(TAG_WIDTH)) tags (
            .clock(clock), .reset(reset), .write_valid(write_line && fill_way==WAY_WIDTH'(way)),
            .write_addr(fill_set), .write_data(TAG_WIDTH'(fill_addr >> (OFFSET_BITS+SET_BITS))),
            .read_addr(req_set), .read_data(selected_tag));
        for (genvar set_id = 0; set_id < SETS; set_id = set_id+1) begin : g_match
            assign valids[set_id] = set_select[set_id] && line_valid[set_id*ICACHE_WAYS+way];
        end
        assign way_valid[way] = |valids;
        assign way_hit[way] = way_valid[way] && selected_tag==req_tag;
    end
    always_comb begin
        replacement = 0;
        for (int set_id = 0; set_id < SETS; set_id = set_id+1)
            replacement = replacement | (replace_way[set_id] & {WAY_WIDTH{set_select[set_id]}});
    end
    assign selected_replace = replacement;

    always_comb begin
        hit_found = 0;
        hit_way = 0;
        invalid_found = 0;
        victim_way = selected_replace;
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
        ic_req_ready = !reset && !write_line && req_addr[31:28] == 0 &&
            (hit_found || !fill_busy ||
             (same_fill && !fill_installed && (!waiter_valid || fetch_redirect_valid)));
        rsp_insts = 0;
        for (int lane=0; lane<FETCH_WIDTH; lane=lane+1) begin
            if (hit_pending && lane < hit_count_q)
                rsp_insts[lane*32 +: 32] = ram_data[int'(hit_way_q)*LINE_BITS+(int'(hit_word_q)+lane)*32 +: 32];
            else if (fill_response && lane < waiter_count)
                rsp_insts[lane*32 +: 32] = fill_data[(int'(waiter_word)+lane)*32 +: 32];
        end
        // The response belongs to the captured request generation. Recovery
        // clears the frontend owners at the edge; keep this preview independent
        // of redirect so cancellation does not feed the instruction payload.
        ic_rsp_valid = !reset && (hit_pending || fill_response);
        if (hit_pending)
            ic_rsp_payload = {hit_gen_q, hit_id_q, hit_count_q, rsp_insts};
        else
            ic_rsp_payload = {waiter_gen, waiter_id, waiter_count, rsp_insts};
    end
    assign if_req_valid = !reset && fill_busy && sent_count < FCW'(LINE_WORDS);
    assign if_req_payload = {fill_gen, sent_count[IF_ID_WIDTH-1:0], fill_addr + (32'(sent_count) << 2)};

    generate
        for (genvar way = 0; way < ICACHE_WAYS; way = way + 1) begin : data_way
            wire writing = write_line && fill_way == WAY_WIDTH'(way);
            sram_fakeram #(.DEPTH(SETS), .WIDTH(LINE_BITS)) data_ram (
                .clk(clock), .en(writing || (hit_fire && hit_way == WAY_WIDTH'(way))),
                .we(writing), .wmask(1'b1), .addr(writing ? fill_set : req_set),
                .wdata(fill_data), .rdata(ram_data[way*LINE_BITS +: LINE_BITS])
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
            received_count <= 0;
        end else begin
            if (fetch_redirect_valid) waiter_valid <= 0;
            hit_pending <= hit_fire;
            if (hit_fire) begin
                hit_way_q <= hit_way;
                hit_word_q <= req_word;
                hit_gen_q <= req_gen;
                hit_id_q <= req_id;
                hit_count_q <= req_count;
            end
            if (request_fire && !hit_found) begin
                waiter_valid <= 1;
                waiter_gen <= req_gen;
                waiter_id <= req_id;
                waiter_count <= req_count;
                waiter_word <= req_word;
            end
            if (fill_capture[0]) begin fill_busy<=1; fill_installed<=0; end
            if (fill_capture[1]) fill_addr[15:0]<=new_fill_addr[15:0];
            if (fill_capture[2]) fill_addr[31:16]<=new_fill_addr[31:16];
            if (fill_capture[3]) fill_set<=req_set;
            if (fill_capture[4]) fill_way<=victim_way;
            if (fill_capture[5]) fill_gen<=req_gen;
            if (fill_capture[6]) begin sent_count<=0; received_count<=0; end
            if (fill_capture[7]) line_valid[int'(req_set)*ICACHE_WAYS+int'(victim_way)]<=0;
            if (if_req_valid && if_req_ready) sent_count <= sent_count + 1'b1;
            if (if_rsp_valid && fill_busy && !fill_installed && return_gen == fill_gen) begin
                fill_data[int'(return_word)*32 +: 32] <= if_rsp_payload[31:0];
                received_count <= received_count + 1'b1;
            end
            if (write_line) begin
                fill_installed <= 1;
                line_valid[int'(fill_set)*ICACHE_WAYS+int'(fill_way)] <= 1;
            end
            if (fill_busy && fill_installed && (!waiter_valid || fetch_redirect_valid || !hit_pending)) begin
                fill_busy <= 0;
                if (!(request_fire && !hit_found)) waiter_valid <= 0;
            end
        end
    end
endmodule
