module fetch #(
    parameter integer FETCH_WIDTH = 2,
    parameter integer FETCH_QUEUE_DEPTH = 16,
    parameter integer IFETCH_OUTSTANDING = 8,
    parameter integer ICACHE_LINE_BYTES = 64,
    parameter integer GEN_WIDTH = 16,
    parameter [31:0] RESET_PC = 32'h00000000
) (
    input wire clock, reset,

    /* -- 分支控制接口 -- */
    input wire fetch_redirect_valid,
    /*
     * fetch_redirect_payload[47:0]：取指重定向信息
     * pc [47:16]：重定向后的取指地址
     * gen[15: 0]：新的取指代际编号
     */
    input wire [31+GEN_WIDTH:0] fetch_redirect_payload,

    /* -- 分支预测器接口 -- */
    // 提交给分支预测器的起始 PC
    output wire [31:0] lookup_pc,
    // 预测两条指令是否发生跳转
    input wire [FETCH_WIDTH-1:0] pred_taken,
    // 第一、二条指令预测预测的下一条指令地址
    input wire [32*FETCH_WIDTH-1:0] pred_npc,

    /* -- icache 接口 -- */
    output wire ic_req_valid,
    input wire ic_req_ready,
    /*
     * ic_req_payload[53:0]：取指请求，保证在同一个缓存行中
     * gen  [53:38]：取指代际编号
     * id   [37:34]：取指队列起始下标
     * count[33:32]：请求指令数量
     * addr [31: 0]：起始指令地址
     */
    output wire [IC_REQ_BITS-1:0] ic_req_payload,
    // ic_rsp 总是 ready 的，只需 valid
    input wire ic_rsp_valid,
    /*
     * ic_rsp_payload[85:0]：取指响应
     * gen  [85:70]：取指代际编号
     * id   [69:66]：取指队列起始下标
     * count[65:64]：返回指令数量
     * inst1[63:32]：第二条指令
     * inst0[31: 0]：第一条指令
     */
    input wire [IC_RSP_BITS-1:0] ic_rsp_payload,

    /* -- decode 接口 -- */
    output wire fetch_valid,
    input wire fetch_ready,
    output wire [DCW-1:0] fetch_count, // 本周期输出的有效指令数量
    /* 
     * fetch_packet[191:0]：取指结果
     * packet1[191:96]：第二条指令的信息
     * packet0[ 95: 0]：第一条指令的信息
     *
     * 每个 packet[95:0] 的内部结构：
     * pc      [95:64]：当前指令地址
     * inst    [63:32]：32 位指令内容
     * pred_npc[31: 0]：预测的下一条指令地址
     */
    output wire [96*FETCH_WIDTH-1:0] fetch_packet
);
    localparam integer FIDW=$clog2(FETCH_QUEUE_DEPTH);
    localparam integer DCW=$clog2(FETCH_WIDTH+1);
    localparam integer IC_REQ_BITS=GEN_WIDTH+FIDW+DCW+32;
    localparam integer IC_RSP_BITS=GEN_WIDTH+FIDW+DCW+32*FETCH_WIDTH;
    localparam integer QCW=$clog2(FETCH_QUEUE_DEPTH+1);
    localparam integer OCW=$clog2(IFETCH_OUTSTANDING+1);
    /*
     * state[i][1:0]：取指队列中第 i 项的状态
     * 00：Free，空闲，尚未分配
     * 10：Waiting，已经发出取指请求，等待指令返回
     * 11：Ready，指令已经就绪，等待交付 Decode
     * 01：未使用
     */   
    reg [1:0] state [0:FETCH_QUEUE_DEPTH-1];
    reg [FIDW-1:0] head_q, tail_q; // 队头、队尾
    reg [QCW-1:0] count_q; // 已占用的队列数量
    reg [OCW-1:0] outstanding_q; // 已请求未返回的指令数量
    
    reg [GEN_WIDTH-1:0] fetch_gen; // 当前取指的 gen
    reg [31:0] next_pc; // 尚未成功分配的下一批取指请求的起始 PC

    // 解析分支控制发来的重定向 pc 和 gen
    wire [31:0] redir_pc=fetch_redirect_payload[GEN_WIDTH +: 32];
    wire [GEN_WIDTH-1:0] redir_gen=fetch_redirect_payload[GEN_WIDTH-1:0];
    // 当前正确的状态
    wire [31:0] cur_pc=fetch_redirect_valid?redir_pc:next_pc; // 应该取指的 pc
    wire [GEN_WIDTH-1:0] cur_gen=fetch_redirect_valid?redir_gen:fetch_gen; // 正确的 gen
    wire [FIDW-1:0] cur_tail=fetch_redirect_valid?FIDW'(0):tail_q; // 新的 tail
    wire [QCW-1:0] cur_count_q=fetch_redirect_valid?QCW'(0):count_q; // 新的 count
    wire [OCW-1:0] cur_outstanding=fetch_redirect_valid?OCW'(0):outstanding_q; // 新的 outstanding

    wire running=!reset && !fetch_redirect_valid; // 是否处于正常取指状态
    
    assign lookup_pc=next_pc; // 给分支预测器始终是旧的 pc

    localparam integer LINE_WORDS=ICACHE_LINE_BYTES/4;
    localparam integer LINE_W=$clog2(LINE_WORDS);

    // 每个取指 lane 的 pc+4
    wire [31:0] lane_next_pc [0:FETCH_WIDTH-1];
    for (genvar lane=0; lane<FETCH_WIDTH; lane=lane+1) begin : g_lane_pc
        pc_increment #(.WORDS(lane+1)) inc_next(.pc(cur_pc),.next_pc(lane_next_pc[lane]));
    end

    reg [DCW-1:0] create_count; // 本次计划创建的指令数量
    reg [31:0] create_next_pc; // 本批取指完成后，下一批取指的起始 PC
    reg [FETCH_WIDTH*33-1:0] create_meta; // 本批每条指令的分支预测信息
    reg stop_create; // 是否停止继续创建指令
    always @* begin
        create_count=0; create_next_pc=cur_pc; create_meta=0; stop_create=0;
        for (integer lane=0; lane<FETCH_WIDTH; lane=lane+1) begin
            // 默认不跳转
            create_meta[lane*33 +: 33]={lane_next_pc[lane],1'b0};
            // 认为跳转
            if (!fetch_redirect_valid && cur_pc[31:28]==0 && pred_taken[lane])
                create_meta[lane*33 +: 33]={pred_npc[lane*32 +: 32],1'b1};

            // 1. 没有停止创建； 2. 取指队列有空位
            // 3. 不能跨越缓存行；4. 不能超过未完成取指数量上限    
            if (!stop_create && int'(cur_count_q)+lane<FETCH_QUEUE_DEPTH &&
                int'(cur_pc[2 +: LINE_W])+lane<LINE_WORDS &&
                (cur_pc[31:28]!=0 || int'(cur_outstanding)+lane<IFETCH_OUTSTANDING)) begin
                create_count=create_count+1'b1;
                create_next_pc=create_meta[lane*33+1 +: 32];
                if (create_meta[lane*33]) stop_create=1; // 如果跳转，则停止创建
            end else stop_create=1;
        end
    end

    // 暂存的取指请求
    reg offer_valid;
    reg [DCW-1:0] offer_count;
    reg [31:0] offer_pc, offer_next_pc;
    reg [FETCH_WIDTH*33-1:0] offer_meta;

    // 用 offer 和 create 得到 request
    wire cur_offer=fetch_redirect_valid?1'b0:offer_valid;
    wire [DCW-1:0] request_count=cur_offer?offer_count:create_count;
    wire [31:0] request_pc=cur_offer?offer_pc:cur_pc;
    wire [31:0] request_next_pc=cur_offer?offer_next_pc:create_next_pc;
    wire [FETCH_WIDTH*33-1:0] request_meta=cur_offer?offer_meta:create_meta;
    wire request_ram=request_pc[31:28]==0;

    // 是否给 icache 发送请求
    assign ic_req_valid=!reset && request_count!=0 && request_ram;
    assign ic_req_payload={cur_gen,cur_tail,request_count,request_pc};
    wire req_fire=ic_req_valid && ic_req_ready; // 成功发送给 icache
    wire create_fire=!reset && request_count!=0 && (!request_ram || req_fire); // 成功在 Fetch Queue 中分配对应的指令项

    // 解析 icache 返回的 {count, id, gen}
    wire [DCW-1:0] rsp_count=ic_rsp_payload[32*FETCH_WIDTH +: DCW]; 
    wire [FIDW-1:0] rsp_id=ic_rsp_payload[32*FETCH_WIDTH+DCW +: FIDW];
    wire [GEN_WIDTH-1:0] rsp_gen=ic_rsp_payload[32*FETCH_WIDTH+DCW+FIDW +: GEN_WIDTH];
    // 判断响应是否有效
    wire rsp_current=running && ic_rsp_valid && rsp_gen==fetch_gen; 

    localparam integer BANK_DEPTH=FETCH_QUEUE_DEPTH/FETCH_WIDTH;
    localparam integer BIW=(BANK_DEPTH>1)?$clog2(BANK_DEPTH):1;
    wire [FIDW-1:0] read_slot [0:FETCH_WIDTH-1]; // 第 lane 条待输出指令的逻辑队列下标
    wire [64:0] head_meta [0:FETCH_WIDTH-1];     // 对应指令的 PC 和预测信息
    wire [31:0] head_inst [0:FETCH_WIDTH-1];     // 对应的指令内容
    wire [FETCH_WIDTH*65-1:0] meta_bank_data [0:FETCH_WIDTH-1]; // Meta Bank 的原始读口
    wire [FETCH_WIDTH*32-1:0] inst_bank_data [0:FETCH_WIDTH-1]; // 指令 Bank 的原始读口
    for (genvar lane=0; lane<FETCH_WIDTH; lane=lane+1) begin : g_lane
        assign read_slot[lane]=head_q+FIDW'(lane); // 读取队头 + lane
        assign head_meta[lane]=meta_bank_data[int'(read_slot[lane])%FETCH_WIDTH][lane*65 +: 65];
        assign head_inst[lane]=inst_bank_data[int'(read_slot[lane])%FETCH_WIDTH][lane*32 +: 32];
    end

    // 用FETCH_WIDTH个 bank 做 interleaving
    for (genvar bank=0; bank<FETCH_WIDTH; bank=bank+1) begin : g_bank
        reg meta_write, inst_write; // 写使能
        reg [BIW-1:0] meta_addr, inst_addr; // 写入地址
        reg [64:0] meta_data; // 待写入的 meta
        reg [31:0] inst_data; // 待写入的指令
        wire [FETCH_WIDTH*BIW-1:0] read_addr; // 两个 RAM 共用的所有读口地址
        for (genvar lane=0; lane<FETCH_WIDTH; lane=lane+1) begin : g_read
            // bank 内地址为 read_slot[lane]/FETCH_WIDTH
            assign read_addr[lane*BIW +: BIW]=BIW'(int'(read_slot[lane])/FETCH_WIDTH);
        end
        
        always @* begin
            meta_write=0; inst_write=0; meta_addr=0; inst_addr=0; meta_data=0; inst_data=0;
            for (integer lane=0; lane<FETCH_WIDTH; lane=lane+1) begin
                if (create_fire && lane<int'(request_count) && // 插入了取指队列并且当前 lane 有
                    ((int'(cur_tail)+lane)%FETCH_QUEUE_DEPTH)%FETCH_WIDTH==bank) begin // 要在 bank 写入
                    meta_write=1;
                    meta_addr=BIW'(((int'(cur_tail)+lane)%FETCH_QUEUE_DEPTH)/FETCH_WIDTH);
                    meta_data={request_pc+32'(lane*4),request_meta[lane*33 +: 33]};
                    // 如果不请求 ram，无需请求 icache
                    if (!request_ram) begin inst_write=1; inst_addr=meta_addr; end
                end
                if (rsp_current && lane<int'(rsp_count) && // 得到了回复并且当前 lane 有
                    ((int'(rsp_id)+lane)%FETCH_QUEUE_DEPTH)%FETCH_WIDTH==bank) begin // 要在 bank 写入
                    inst_write=1;
                    inst_addr=BIW'(((int'(rsp_id)+lane)%FETCH_QUEUE_DEPTH)/FETCH_WIDTH);
                    inst_data=ic_rsp_payload[lane*32 +: 32];
                end
            end
        end
        payload_ram #(
            .DEPTH(BANK_DEPTH),
            .WIDTH(65),
            .READ_PORTS(FETCH_WIDTH)
        ) metadata (
            .clock(clock),
            .reset(reset),
            .write_valid(meta_write),
            .write_addr(meta_addr),
            .write_data(meta_data),
            .read_addr(read_addr),
            .read_data(meta_bank_data[bank])
        );

        payload_ram #(
            .DEPTH(BANK_DEPTH),
            .WIDTH(32),
            .READ_PORTS(FETCH_WIDTH)
        ) instructions (
            .clock(clock),
            .reset(reset),
            .write_valid(inst_write),
            .write_addr(inst_addr),
            .write_data(inst_data),
            .read_addr(read_addr),
            .read_data(inst_bank_data[bank])
        );
    end

    // 将数据交付给 decode
    reg stop_ready; // 是否停止继续读取后续指令
    reg [DCW-1:0] ready_count; // 本周期队头连续就绪的指令数量
    reg [96*FETCH_WIDTH-1:0] ready_packet; // 本周期组合逻辑生成的输出数据包
    reg read_ready; // 当前遍历的指令是否就绪
    reg [95:0] read_packet; // 当前遍历的单条指令的数据包
    always @* begin
        ready_count=0; ready_packet=0; stop_ready=0; read_ready=0; read_packet=0;
        for (integer lane=0; lane<FETCH_WIDTH; lane=lane+1) begin // 输出 lane
            // 拼装 decode 所需要的数据包
            read_packet={head_meta[lane][64:33],head_inst[lane],head_meta[lane][32:1]};
            read_ready=state[read_slot[lane]]==3; // 直接 ready

            // icache 响应旁路
            for (integer word_no=0; word_no<FETCH_WIDTH; word_no=word_no+1) 
                if (rsp_current && word_no<int'(rsp_count) && state[read_slot[lane]]==2 &&
                    read_slot[lane]==FIDW'(int'(rsp_id)+word_no)) begin
                    read_ready=1;
                    read_packet[63:32]=ic_rsp_payload[word_no*32 +: 32];
                end
            
            // 统计连续就绪的指令
            ready_packet[lane*96 +: 96]=read_packet;
            if (lane>=int'(count_q) || !read_ready) stop_ready=1;
            if (!stop_ready) begin
                ready_count=ready_count+1'b1;
            end
        end
    end

    reg [DCW-1:0] held_count; // 暂存的有效指令数量
    reg [96*FETCH_WIDTH-1:0] held_packet; // 暂存的指令数据包
    reg output_held; // 是否存在尚未被 Decode 接收的输出
    
    // 判断最终的输出
    assign fetch_valid=running && fetch_count!=0;
    assign fetch_count=output_held?held_count:ready_count;
    assign fetch_packet=output_held?held_packet:ready_packet;
    wire out_fire=fetch_valid && fetch_ready; // 握手成功

    // 更新 help 的值
    always @(posedge clock) begin
        if (reset || fetch_redirect_valid) output_held<=0; // 重置
        else if (out_fire) output_held<=0; // 输出
        else if (!output_held && ready_count!=0) begin // 没有 held，且有新的
            output_held<=1; held_count<=ready_count; held_packet<=ready_packet;
        end
    end

    always @(posedge clock) begin
        if (reset) begin
            head_q<=0; tail_q<=0; count_q<=0; outstanding_q<=0; offer_valid<=0;
            next_pc<=RESET_PC; fetch_gen<=0;
        end else if (fetch_redirect_valid) begin // 重定向：允许在清空旧队列的同时创建新路径上的取指请求
            head_q<=0; fetch_gen<=redir_gen; offer_valid<=0;
            tail_q<=create_fire?FIDW'(request_count):FIDW'(0);
            count_q<=create_fire?QCW'(request_count):QCW'(0);
            outstanding_q<=req_fire?OCW'(request_count):OCW'(0);
            next_pc<=create_fire?request_next_pc:redir_pc;
        end else begin
            // 两个计数器
            outstanding_q<=outstanding_q+(req_fire?OCW'(request_count):OCW'(0))-
                (rsp_current?OCW'(rsp_count):OCW'(0));
            count_q<=count_q+(create_fire?QCW'(request_count):QCW'(0))-
                (out_fire?QCW'(fetch_count):QCW'(0));
            // 队头队尾
            if (out_fire) head_q<=head_q+FIDW'(fetch_count);
            if (create_fire) begin
                tail_q<=tail_q+FIDW'(request_count); next_pc<=request_next_pc; offer_valid<=0;
            end else if (!offer_valid && ic_req_valid) begin // 保存暂存请求
                offer_valid<=1; offer_pc<=next_pc; offer_count<=create_count;
                offer_next_pc<=create_next_pc; offer_meta<=create_meta;
            end
        end
    end

    for (genvar slot=0; slot<FETCH_QUEUE_DEPTH; slot=slot+1) begin : g_slot
        always @(posedge clock) begin
            if (reset) state[slot]<=0; // reset 时都变成 free
            else if (fetch_redirect_valid) begin // 重定向
                state[slot]<=0;
                for (integer lane=0; lane<FETCH_WIDTH; lane=lane+1)
                    if (create_fire && lane<int'(request_count) && FIDW'(lane)==FIDW'(slot))
                        state[slot]<=request_ram?2:3; // 标记为 waiting 或 ready（非 RAM 地址）
            end else begin
                for (integer lane=0; lane<FETCH_WIDTH; lane=lane+1) begin
                    if (rsp_current && lane<int'(rsp_count) && state[slot]==2 && // 收到回复
                        FIDW'(int'(rsp_id)+lane)==FIDW'(slot)) state[slot]<=3;
                    if (out_fire && lane<int'(fetch_count) && // 发送请求给 decode
                        FIDW'(int'(head_q)+lane)==FIDW'(slot)) state[slot]<=0;
                    if (create_fire && lane<int'(request_count) && // 创建请求
                        FIDW'(int'(tail_q)+lane)==FIDW'(slot)) state[slot]<=request_ram?2:3;
                end
            end
        end
    end
endmodule
