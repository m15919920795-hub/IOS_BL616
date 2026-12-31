#include "HBProtocol.h"
#include "GXControlCodec.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

static void write32(uint8_t *p, uint32_t value) {
    for (unsigned i = 0; i < 4; i++) p[i] = (uint8_t)(value >> (i * 8));
}
static size_t packet(uint8_t *p, uint64_t seq, uint32_t size, uint32_t index) {
    uint32_t n = size - index * 1024;
    if (n > 1024) n = 1024;
    memset(p, 0, 1080);
    p[0] = 0x93; p[1] = 1; p[2] = (uint8_t)(56 + n); p[3] = (uint8_t)((56 + n) >> 8);
    p[4] = 2; p[5] = 2; p[7] = 1;
    write32(p + 8, (uint32_t)seq); write32(p + 12, (uint32_t)(seq >> 32));
    write32(p + 32, index); write32(p + 36, (size + 1023) / 1024); write32(p + 40, size);
    p[44] = 0x80; p[45] = 2; p[46] = 0xe0; p[47] = 1; p[48] = 50;
    for (uint32_t i = 0; i < n; i++) p[56 + i] = (uint8_t)((index * 1024 + i) * 31);
    return 56 + n;
}

static void commands_and_ack(void) {
    uint8_t command[4], ack[112], bits[64] = {5};
    hb_write_command(command, true); assert(memcmp(command, "\xef\x00\x04\x00", 4) == 0);
    hb_write_command(command, false); assert(memcmp(command, "\xef\x01\x04\x00", 4) == 0);
    const uint8_t expected[49] = {
        0xef,2,0x31,0,2,2,0,1,1,0,0,0,0,0,0,0,
        0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,
        8,7,6,5,4,3,2,1,0,0,0,0,0x11,0,0,0,5
    };
    assert(hb_write_ack(ack, sizeof(ack), UINT64_C(0x0102030405060708), HB_ACK_PARTIAL, bits, 3) == 49);
    assert(memcmp(ack, expected, sizeof(expected)) == 0);
    assert(hb_write_ack(ack, sizeof(ack), 1, HB_ACK_COMPLETE, NULL, 3) == 48);
    assert(ack[2] == 48 && ack[40] == 1 && ack[44] == 16);
    assert(hb_write_ack(ack, sizeof(ack), 1, HB_ACK_DROP, NULL, 3) == 48 && ack[40] == 2);
    assert(hb_write_ack(ack, 10, 1, HB_ACK_COMPLETE, NULL, 3) == 0);
    assert(hb_write_ack(ack, sizeof(ack), 1, HB_ACK_PARTIAL, NULL, 3) == 0);
    assert(hb_write_ack(ack, sizeof(ack), 1, HB_ACK_PARTIAL, bits, 513) == 0);
}

static void reassembly(void) {
    HBReceiver r = {0}; HBFrame *frame; uint8_t p[1080];
    size_t n = packet(p, 1, 2500, 2);
    assert(hb_receiver_feed(&r,p,n,0,&frame) == HB_STORED);
    assert(frame->bitmap[0] == 4 && frame->received == 1);
    assert(hb_receiver_feed(&r,p,n,1,&frame) == HB_DUPLICATE && frame->received == 1);
    n = packet(p,1,2500,0); assert(hb_receiver_feed(&r,p,n,2,&frame) == HB_STORED);
    assert(frame->bitmap[0] == 5);
    n = packet(p,1,2500,1); assert(hb_receiver_feed(&r,p,n,3,&frame) == HB_COMPLETE);
    for (unsigned i = 0; i < 2500; i++) assert(frame->bytes[i] == (uint8_t)(i * 31));
    hb_frame_release_payload(frame);
    assert(hb_receiver_feed(&r,p,n,4,&frame) == HB_DUPLICATE && !frame->bytes);
    n = packet(p,2,2000,0); assert(hb_receiver_feed(&r,p,n,5,&frame) == HB_STORED);
    p[44] = 1; assert(hb_receiver_feed(&r,p,n,6,&frame) == HB_INVALID);
    hb_receiver_expire(&r,506);
    n = packet(p,2,2000,1);
    assert(hb_receiver_feed(&r,p,n,507,&frame) == HB_DUPLICATE);
    assert(frame->status == HB_ACK_DROP && !frame->bytes);
    for (unsigned seq = 3; seq < 8; seq++) {
        n = packet(p,seq,2000,0); assert(hb_receiver_feed(&r,p,n,508,&frame) == HB_STORED);
    }
    n = packet(p,1,2500,0); assert(hb_receiver_feed(&r,p,n,509,&frame) == HB_OLD);
    hb_receiver_reset(&r); assert(r.retired_through == 0);
    n = packet(p,1,4,0); assert(hb_receiver_feed(&r,p,n,510,&frame) == HB_COMPLETE);
    hb_receiver_reset(&r);
}

static void ack_timing(void) {
    HBReceiver r = {0};
    HBFrame *f, *old;
    uint8_t p[1080];

    // 尾片和重复片都不提前发 PARTIAL；50 ms 内收齐时直接确认。
    size_t n = packet(p,1,2500,0);
    assert(hb_receiver_feed(&r,p,n,0,&f) == HB_STORED);
    assert(!hb_frame_take_ack(&r,f,0));
    n = packet(p,1,2500,2);
    assert(hb_receiver_feed(&r,p,n,2,&f) == HB_STORED);
    assert(!hb_frame_take_ack(&r,f,2) && f->bitmap[0] == 5);
    assert(hb_receiver_feed(&r,p,n,10,&f) == HB_DUPLICATE);
    assert(!hb_frame_take_ack(&r,f,12) && !hb_frame_take_ack(&r,f,49));
    n = packet(p,1,2500,1);
    assert(hb_receiver_feed(&r,p,n,50,&f) == HB_COMPLETE);
    assert(!f->partial_sent && hb_frame_take_ack(&r,f,50) && !hb_frame_take_ack(&r,f,51));
    hb_frame_release_payload(f);
    assert(hb_receiver_feed(&r,p,n,60,&f) == HB_DUPLICATE);
    assert(hb_frame_take_ack(&r,f,60) && f->status == HB_ACK_COMPLETE);
    assert(!hb_frame_take_ack(&r,f,139) && hb_frame_take_ack(&r,f,140));
    old = f;

    // 第一个到达的分片可以不是 0 号。第 49 ms 到达的新片不重置首次请求时间。
    n = packet(p,2,2500,1);
    assert(hb_receiver_feed(&r,p,n,190,&f) == HB_STORED);
    assert(!hb_frame_take_ack(&r,old,205));
    assert(hb_receiver_feed(&r,p,n,205,&f) == HB_DUPLICATE);
    assert(!hb_frame_take_ack(&r,f,205));
    n = packet(p,2,2500,0);
    assert(hb_receiver_feed(&r,p,n,239,&f) == HB_STORED);
    assert(!hb_frame_take_ack(&r,f,239) && hb_frame_take_ack(&r,f,240));
    assert(f->bitmap[0] == 3 && !hb_frame_take_ack(&r,f,251) && hb_frame_take_ack(&r,f,252));
    old = f;
    n = packet(p,4,600,0);
    assert(hb_receiver_feed(&r,p,n,253,&f) == HB_COMPLETE);
    assert(hb_frame_take_ack(&r,f,253));
    assert(hb_frame_take_ack(&r,old,253) && old->status == HB_ACK_DROP && !old->bytes);
    assert(!hb_frame_take_ack(&r,old,310));
    n = packet(p,3,600,0);
    assert(hb_receiver_feed(&r,p,n,311,&f) == HB_OLD);

    // 截止时间到达时即使先收到尾片，也只回复 DROP。
    n = packet(p,5,1400,0);
    assert(hb_receiver_feed(&r,p,n,320,&f) == HB_STORED);
    n = packet(p,5,1400,1);
    assert(hb_receiver_feed(&r,p,n,420,&f) == HB_DUPLICATE);
    assert(hb_frame_take_ack(&r,f,420) && f->status == HB_ACK_DROP && r.dropped == 2);
    assert(!hb_frame_take_ack(&r,f,499) && hb_frame_take_ack(&r,f,500));
    hb_receiver_reset(&r);
    for (unsigned seq = 1; seq <= 5; seq++) {
        n = packet(p,seq,1400,0);
        assert(hb_receiver_feed(&r,p,n,seq,&f) == HB_STORED);
    }
    assert(r.evicted.sequence == 1 && r.dropped == 1);
    assert(hb_frame_take_ack(&r,f,105) && f->status == HB_ACK_DROP);
    hb_receiver_reset(&r);
}

static void boundaries(void) {
    uint8_t p[1080]; HBFragment f; HBReceiver r = {0}; HBFrame *frame;
    size_t n = packet(p,UINT64_C(0x0102030405060708),2049,2);
    assert(hb_parse_fragment(p,n,&f) && f.payload_size == 1 && f.sequence == UINT64_C(0x0102030405060708));
    assert(!hb_parse_fragment(NULL, n, &f));
    for (size_t i = 0; i < n; i++) assert(!hb_parse_fragment(p,i,&f));
    p[0] = 0; assert(!hb_parse_fragment(p,n,&f)); p[0] = 0x93;
    write32(p + 32,3); assert(!hb_parse_fragment(p,n,&f));
    packet(p,1,2049,2); write32(p + 40,0xffffffffu); assert(!hb_parse_fragment(p,n,&f));
    packet(p,1,2049,2); write32(p + 36,0xffffffffu); assert(!hb_parse_fragment(p,n,&f));
    for (unsigned i = 0; i < 512; i++) {
        n = packet(p,1,HB_MAX_FRAME_SIZE,i);
        HBResult result = hb_receiver_feed(&r,p,n,0,&frame);
        assert(result == (i == 511 ? HB_COMPLETE : HB_STORED));
    }
    hb_receiver_reset(&r);
    uint32_t random = 123;
    for (unsigned i = 0; i < 20000; i++) {
        n = packet(p,(i % 8) + 1,2049,i % 3);
        random = random * 1664525u + 1013904223u;
        p[random % n] ^= (uint8_t)(random >> 24);
        hb_receiver_feed(&r,p,random % (n + 1),i,&frame);
        hb_receiver_expire(&r,i);
    }
    hb_receiver_reset(&r);
}
static void fragment_log(void) {
    HBReceiver r = {0};
    HBFrame *f;
    uint8_t p[1080], ack[112];
    char indices[HB_INDEX_TEXT_SIZE];
    assert(hb_expected_sequence(&r) == 0);
    // 序号可从任意值开始。尾片先到也等满 50 ms，保留首次位图以便核对后续补片。
    const uint64_t seq = UINT64_C(0x10000002a);
    size_t n = packet(p, seq, 10241, 10);
    assert(hb_receiver_feed(&r, p, n, 1, &f) == HB_STORED);
    assert(hb_expected_sequence(&r) == seq && !hb_frame_take_ack(&r, f, 1));
    assert(!hb_frame_take_ack(&r, f, 50) && hb_frame_take_ack(&r, f, 51));
    assert(hb_write_ack(ack, sizeof ack, seq, f->status, f->bitmap, f->info.count) == 50);
    hb_fragment_ranges(indices, ack + 48, 11, false);
    assert(strcmp(indices, "0-9") == 0);
    for (unsigned i = 0; i < 10; ++i) {
        if (i == 1 || i == 8) continue;
        n = packet(p, seq, 10241, i);
        assert(hb_receiver_feed(&r, p, n, 55, &f) == HB_STORED);
    }
    assert(hb_frame_take_ack(&r, f, 63));
    hb_fragment_ranges(indices, f->bitmap, 11, true);
    assert(strcmp(indices, "0,2-7,9-10") == 0);
    hb_fragment_ranges(indices, f->bitmap, 11, false);
    assert(strcmp(indices, "1,8") == 0);
    n = packet(p, seq, 10241, 1);
    assert(hb_receiver_feed(&r, p, n, 64, &f) == HB_STORED);
    assert(hb_receiver_feed(&r, p, n, 65, &f) == HB_DUPLICATE);
    n = packet(p, seq, 10241, 8);
    assert(hb_receiver_feed(&r, p, n, 66, &f) == HB_COMPLETE);
    assert(hb_expected_sequence(&r) == seq + 1);
    hb_fragment_ranges(indices, f->first_request_bitmap, 11, false);
    assert(strcmp(indices, "0-9") == 0);
    hb_fragment_ranges(indices, f->bitmap, 11, false);
    assert(!indices[0]);
    n = packet(p, seq + 1, 1300, 0);
    assert(hb_receiver_feed(&r, p, n, 67, &f) == HB_STORED);
    HBFrame *first = f;
    n = packet(p, seq + 2, 1300, 0);
    assert(hb_receiver_feed(&r, p, n, 68, &f) == HB_STORED);
    HBFrame *second = f;
    assert(hb_expected_sequence(&r) == seq + 1);
    assert(hb_frame_take_ack(&r, first, 117));
    assert(!hb_frame_take_ack(&r, second, 117) && hb_frame_take_ack(&r, second, 118));
    hb_receiver_expire(&r, 167);
    assert(hb_expected_sequence(&r) == seq + 2);
    hb_receiver_expire(&r, 168);
    assert(hb_expected_sequence(&r) == seq + 3);
    hb_receiver_reset(&r);
    uint8_t bits[HB_BITMAP_SIZE];
    memset(bits, 0x55, sizeof bits);
    hb_fragment_ranges(indices, bits, HB_MAX_FRAGMENTS, false);
    assert(strstr(indices, "1,3,5,7,9,11") == indices && strstr(indices, ",509,511"));
    memset(bits, 0xff, sizeof bits);
    hb_fragment_ranges(indices, bits, HB_MAX_FRAGMENTS, true);
    assert(strcmp(indices, "0-511") == 0);
    hb_fragment_ranges(indices, bits, HB_MAX_FRAGMENTS + 1, true);
    assert(!indices[0]);
    r.newest_fragment = UINT64_MAX;
    assert(hb_expected_sequence(&r) == 0);
}

// 同一个接收器先收新版再收旧版。覆盖一字节尾片、短尾片、整片和补发。
static void fragment_tail_roundtrip(void) {
    HBReceiver r = {0};
    uint8_t p[HB_HEADER_SIZE + HB_FRAGMENT_SIZE], original[sizeof(p)];
    HBFrame *frame;
    for (unsigned mode = 0; mode < 2; mode++) {
        if (!mode) r.restore_fragment_tail = true;
        else assert(!r.restore_fragment_tail);
        for (uint32_t tail = 1; tail <= HB_FRAGMENT_SIZE; tail++) {
            uint32_t size = HB_FRAGMENT_SIZE + tail;
            uint64_t now = 5 * tail;
            size_t n = packet(p, tail, size, 1);
            if (!mode) p[n - 1] ^= 0xAA;
            memcpy(original, p, n);
            assert(hb_receiver_feed(&r, p, n, now, &frame) == HB_STORED);
            assert(!hb_frame_take_ack(&r, frame, now) && frame->bitmap[0] == 2);
            assert(hb_receiver_feed(&r, p, n, now + 1, &frame) == HB_DUPLICATE);
            assert(memcmp(original, p, n) == 0);

            n = packet(p, tail, size, 0);
            if (!mode) p[n - 1] ^= 0xAA;
            assert(hb_receiver_feed(&r, p, n, now + 2, &frame) == HB_COMPLETE);
            assert(hb_receiver_feed(&r, p, n, now + 3, &frame) == HB_DUPLICATE);
            for (uint32_t i = 0; i < size; i++) assert(frame->bytes[i] == (uint8_t)(i * 31));
            hb_frame_release_payload(frame);
        }
        packet(p, 1025, 1, 0);
        p[2] = HB_HEADER_SIZE;
        assert(hb_receiver_feed(&r, p, HB_HEADER_SIZE, 6000, &frame) == HB_INVALID);
        hb_receiver_reset(&r);
    }
}

static void b_ack_control(void) {
    HBFrame f = {.info = {.sequence = 7, .count = 10}, .bitmap = {0x55, 1}};
    uint8_t data[63], out[HB_ACK_MAX_SIZE];
    for (unsigned i = 0; i < sizeof(data); ++i) data[i] = (uint8_t)i;
    HBAckControl tx = {data, 62, 0x12345678};
    const uint8_t suffix[] = {0, 0, 0x19, 0x32, 8, 0x18, 0, 0};
    assert(hb_write_b_ack(out, sizeof(out), &f, &tx) == 108);
    assert(out[8] == 1 && out[12] == 0x78 && out[15] == 0x12 && out[16] == 62);
    assert(!memcmp(out + 18, data, 62) && !memcmp(out + 80, suffix, 8));
    assert(out[104] == 0x55 && out[105] == 0xfd && out[106] == 255 && out[107] == 255);
    f.status = HB_ACK_COMPLETE;
    assert(hb_write_b_ack(out, sizeof(out), &f, &tx) == 124);
    assert(out[8] == 2 && out[88] == 7 && out[96] == 1 && out[108] == 8 && out[116] == 3);
    f.info.count = HB_MAX_FRAGMENTS;
    assert(hb_write_b_ack(out, sizeof(out), &f, &tx) == sizeof(out));
    assert(!hb_write_b_ack(out, sizeof(out)-1, &f, &tx));
    tx.length = 63;
    assert(!hb_write_b_ack(out, sizeof(out), &f, &tx));
    tx = (HBAckControl){.sequence = 9};
    f.status = HB_ACK_DROP;
    assert(hb_write_b_ack(out, sizeof(out), &f, &tx) == 104);
    assert(out[12] == 9 && out[16] == 8 && out[96] == 2);
    for (int i = 18; i < 80; ++i) assert(out[i] == 0);
}

static void vehicle_tx_control(void) {
    uint8_t payload[GXVehicleTXMaxBytes], frame[GXVehicleTXMaxBytes + GXControlFrameOverhead];
    const char text[] = "11 22 33 44 55";
    const uint8_t sample[] = {0xcc,0x5a,0,0x99,6,0x11,0x22,0x33,0x44,0x55,0x8e};
    assert(GXVehicleTXParseHex(text, strlen(text), payload) == 5);
    assert(GXControlEncodeFrame(frame, sizeof(frame), 123, GXControlVehicleTX, payload, 5) == sizeof(sample));
    assert(!memcmp(frame, sample, sizeof(sample)));
    const char spaced[] = " \taaBB 00\r\nFf ";
    assert(GXVehicleTXParseHex(spaced, strlen(spaced), payload) == 4);
    assert(!memcmp(payload, "\xaa\xbb\x00\xff", 4));
    const char *bad[] = {"", "  ", "1 2", "A", "12ze", "0x11", "112"};
    for (size_t i = 0; i < sizeof(bad)/sizeof(bad[0]); i++)
        assert(!GXVehicleTXParseHex(bad[i], strlen(bad[i]), payload));
    char zeros[258];
    memset(zeros, '0', sizeof(zeros));
    assert(!GXVehicleTXParseHex(zeros, sizeof(zeros), payload));
    for (size_t n = 1; n <= 128; ++n) {
        assert(GXVehicleTXParseHex(zeros, 2*n, payload) == n);
        assert(GXControlEncodeFrame(frame, sizeof(frame), 0, 0x99, payload, n) == n + 6);
        assert(frame[4] == n+1 && frame[n+5] == (0x99 ^ (n+1)));
        assert(!GXControlEncodeFrame(frame, n+5, 0, 0x99, payload, n));
    }
    assert(!GXControlEncodeFrame(frame, sizeof(frame), 0, 0x99, payload, 0));
    assert(!GXControlEncodeFrame(frame, sizeof(frame), 0, 0x99, payload, 129));
    payload[0] = 1;
    assert(GXControlEncodeFrame(frame, sizeof(frame), 1, 0x01, payload, 1) == 7);
    assert(!memcmp(frame, "\xcc\x5a\x01\x01\x02\x01\x03", 7));
    puts("GX UDP vehicle TX HEX, lengths 1..128, checksum and control frame tests passed");
}

static size_t repair_packet(uint8_t *p, uint64_t seq, uint32_t index, uint8_t pass) {
    size_t n = packet(p, seq, 2500, index);
    memcpy(p + 52, "GXR", 3);
    p[55] = pass;
    return n;
}

static void single_repair(void) {
    HBReceiver r = {0};
    HBFrame *f;
    uint8_t p[1080];
    size_t n = repair_packet(p, 1, 0, 0);
    assert(hb_receiver_feed(&r,p,n,0,&f) == HB_STORED);
    assert(!hb_frame_take_ack(&r,f,1));
    n = repair_packet(p,1,2,0);
    assert(hb_receiver_feed(&r,p,n,2,&f) == HB_STORED);
    assert(hb_frame_take_ack(&r,f,2) && f->first_request_bitmap[0] == 5);
    assert(!hb_frame_take_ack(&r,f,14));
    hb_receiver_expire(&r,110);
    assert(f->status == HB_ACK_PARTIAL && !r.dropped);
    n = repair_packet(p,1,1,2);
    assert(hb_receiver_feed(&r,p,n,111,&f) == HB_COMPLETE && f->repaired_parts == 1);
    assert(hb_frame_take_ack(&r,f,111));
    assert(hb_receiver_feed(&r,p,n,112,&f) == HB_DUPLICATE && f->repaired_parts == 1);
    assert(f->duplicate_repair == 1 && f->repaired_bitmap[0] == 2 && f->completed_ms == 111);
    assert(f->duplicate_bitmap[0] == 2 && f->duplicate_original == 0);
    assert(!hb_frame_take_ack(&r,f,112) && !hb_frame_take_ack(&r,f,200));
    n = repair_packet(p,2,0,0);
    assert(hb_receiver_feed(&r,p,n,201,&f) == HB_STORED);
    assert(!hb_frame_take_ack(&r,f,212) && !hb_frame_take_ack(&r,f,213));
    assert(!hb_frame_take_ack(&r,f,225));
    n = repair_packet(p,3,0,0);
    assert(hb_receiver_feed(&r,p,n,226,&f) == HB_STORED);
    assert(r.evicted.sequence == 2 && r.dropped == 1);
    n = repair_packet(p,2,1,1);
    assert(hb_receiver_feed(&r,p,n,227,&f) == HB_OLD);
    n = repair_packet(p,3,2,0);
    assert(hb_receiver_feed(&r,p,n,228,&f) == HB_STORED && hb_frame_take_ack(&r,f,228));
    n = repair_packet(p,3,1,0);
    assert(hb_receiver_feed(&r,p,n,229,&f) == HB_COMPLETE && !f->repaired_parts);
    hb_receiver_reset(&r);
    puts("GXR single feedback, repair attribution and frame retirement tests passed");
}

static void tail_only_feedback(void) {
    HBReceiver r = {0};
    HBFrame *f;
    uint8_t p[1080];
    // 复现 #5037，仅 0、1 到达时即使超时也不请求 2～12。
    for (uint32_t i = 0; i < 13; i++) {
        size_t n = packet(p,5037,13000,i);
        memcpy(p + 52,"GXR",3);
        uint64_t now = i < 2 ? i : 200 + i;
        assert(hb_receiver_feed(&r,p,n,now,&f) == (i == 12 ? HB_COMPLETE : HB_STORED));
        assert(hb_frame_take_ack(&r,f,now) == (i == 12));
        if (i == 1) {
            assert(!hb_frame_take_ack(&r,f,13) && !hb_frame_take_ack(&r,f,201));
            assert(!f->partial_sent && f->status == HB_ACK_PARTIAL);
        }
    }
    assert(!f->partial_sent && !r.dropped && f->status == HB_ACK_COMPLETE);
    // 先到尾片，随后另一个原始分片到达，定时检查仍能识别位图中的尾片。
    size_t n = repair_packet(p,5038,2,0);
    assert(hb_receiver_feed(&r,p,n,220,&f) == HB_STORED);
    n = repair_packet(p,5038,1,0);
    assert(hb_receiver_feed(&r,p,n,221,&f) == HB_STORED);
    assert(hb_frame_take_ack(&r,f,221) && f->first_request_bitmap[0] == 6);
    assert(hb_receiver_feed(&r,p,n,222,&f) == HB_DUPLICATE && f->duplicate_original == 1);
    assert(f->duplicate_bitmap[0] == 2 && f->duplicate_repair == 0);
    assert(!hb_frame_take_ack(&r,f,300));
    n = repair_packet(p,5038,0,1);
    assert(hb_receiver_feed(&r,p,n,301,&f) == HB_COMPLETE);
    assert(f->repaired_bitmap[0] == 1 && hb_frame_take_ack(&r,f,301));
    // 尾片丢失时即使只有这一片未到也不请求，下帧到达后放弃旧帧。
    for (uint32_t i = 0; i < 2; i++) {
        n = repair_packet(p,5039,i,0);
        assert(hb_receiver_feed(&r,p,n,310+i,&f) == HB_STORED);
    }
    assert(!hb_frame_take_ack(&r,f,600) && !f->partial_sent);
    n = repair_packet(p,5040,0,0);
    assert(hb_receiver_feed(&r,p,n,601,&f) == HB_STORED && r.dropped == 1);
    assert(r.evicted.sequence == 5039);
    hb_receiver_reset(&r);
    puts("GXR tail-only ACK, delayed first batch, duplicate sources and lost tail passed");
}

static void tail_retry_feedback(void) {
    HBReceiver r = {0};
    HBFrame *f;
    uint8_t p[1080];
    size_t n;
    // 首发只丢尾片，板端重送后直接收齐，不需要请求其他分片。
    for (unsigned i = 0; i < 3; i++) {
        n = repair_packet(p,1,i,i == 2);
        p[51] = i == 2;
        assert(hb_receiver_feed(&r,p,n,i*20,&f) == (i == 2 ? HB_COMPLETE : HB_STORED));
        assert(hb_frame_take_ack(&r,f,i*20) == (i == 2));
    }
    assert(f->tail_retry_count == 1 && f->repaired_parts == 1 && !f->partial_sent && !f->repeating_ack);
    assert(hb_receiver_feed(&r,p,n,42,&f) == HB_DUPLICATE && !hb_frame_take_ack(&r,f,42));

    // PARTIAL 丢失，按最新位图再反馈一次。再次收到相同尾片不能循环请求。
    n = repair_packet(p,2,2,0);
    assert(hb_receiver_feed(&r,p,n,50,&f) == HB_STORED && hb_frame_take_ack(&r,f,50));
    n = repair_packet(p,2,0,0);
    assert(hb_receiver_feed(&r,p,n,51,&f) == HB_STORED && !hb_frame_take_ack(&r,f,51));
    n = repair_packet(p,2,2,1); p[51] = 1;
    assert(hb_receiver_feed(&r,p,n,70,&f) == HB_DUPLICATE && hb_frame_take_ack(&r,f,70));
    assert(f->repeating_ack && f->bitmap[0] == 5 && f->first_request_bitmap[0] == 4);
    assert(hb_receiver_feed(&r,p,n,71,&f) == HB_DUPLICATE && !hb_frame_take_ack(&r,f,71));
    n = repair_packet(p,2,1,1);
    assert(hb_receiver_feed(&r,p,n,72,&f) == HB_COMPLETE && hb_frame_take_ack(&r,f,72));
    assert(!f->repeating_ack && !r.dropped);

    // COMPLETE 丢失。即使 JPEG 已释放，也只重回确认，不重新显示或重复分配。
    for (unsigned i = 0; i < 3; i++) {
        n = repair_packet(p,3,i,0);
        assert(hb_receiver_feed(&r,p,n,80+i,&f) == (i == 2 ? HB_COMPLETE : HB_STORED));
    }
    assert(hb_frame_take_ack(&r,f,82));
    hb_frame_release_payload(f);
    n = repair_packet(p,3,1,1); p[51] = 1;
    assert(hb_receiver_feed(&r,p,n,91,&f) == HB_DUPLICATE && !hb_frame_take_ack(&r,f,91));
    n = repair_packet(p,3,2,1);
    assert(hb_receiver_feed(&r,p,n,92,&f) == HB_DUPLICATE && !hb_frame_take_ack(&r,f,92));
    p[51] = 1;
    assert(hb_receiver_feed(&r,p,n,102,&f) == HB_DUPLICATE && hb_frame_take_ack(&r,f,102));
    assert(f->repeating_ack && !f->bytes && !f->repaired_parts);
    assert(!hb_frame_take_ack(&r,f,300));
    hb_receiver_reset(&r);
    puts("Tail retry, selective ACK replay and duplicate suppression passed");
}

static void retry_until_complete(void) {
    HBReceiver r = {0};
    HBFrame *f;
    uint8_t p[1080];
    size_t n = repair_packet(p,42,2,0);
    assert(hb_receiver_feed(&r,p,n,0,&f) == HB_STORED && hb_frame_take_ack(&r,f,0));
    assert(f->bitmap[0] == 4 && !f->repeating_ack);
    // 多轮丢失同一片、位图更新、确认丢失和 16 位请求编号回绕。
    const uint16_t ids[] = {1,2,3,255,256,65535,1,2};
    for (unsigned i=0; i<sizeof(ids)/sizeof(ids[0]); ++i) {
        uint64_t now = 500 + i*50;
        if (i == 2 || i == 5) {
            n = repair_packet(p,42,i == 2 ? 0 : 1,1);
            assert(hb_receiver_feed(&r,p,n,now-1,&f) == (i == 2 ? HB_STORED : HB_COMPLETE));
            assert(hb_frame_take_ack(&r,f,now-1) == (i == 5));
            if (i == 5) hb_frame_release_payload(f);
        }
        n = repair_packet(p,42,2,1);
        p[49] = (uint8_t)ids[i]; p[50] = (uint8_t)(ids[i] >> 8); p[51] = 1;
        assert(hb_receiver_feed(&r,p,n,now,&f) == HB_DUPLICATE);
        assert(hb_frame_take_ack(&r,f,now) && f->repeating_ack);
        assert(f->last_retry_id == ids[i] && f->tail_retry_count == i+1);
        assert(f->status == (i < 5 ? HB_ACK_PARTIAL : HB_ACK_COMPLETE));
        assert(f->bitmap[0] == (i < 2 ? 4 : i < 5 ? 5 : 7));
        assert(hb_receiver_feed(&r,p,n,now+1,&f) == HB_DUPLICATE);
        assert(!hb_frame_take_ack(&r,f,now+1) && !hb_frame_take_ack(&r,f,now+40));
        assert(f->tail_retry_count == i+1 && !r.dropped);
        if (i >= 5) assert(!f->bytes);
    }
    hb_receiver_reset(&r);
    puts("Repeated tail requests, updated bitmaps, COMPLETE replay and counter wrap passed");
}

static void status_query_feedback(void) {
    HBReceiver r = {.restore_fragment_tail = true};
    HBFrame *f;
    uint8_t p[1080], q[HB_HEADER_SIZE], ack[HB_ACK_MAX_SIZE];
    size_t n = repair_packet(p, 71, 0, 0);
    memcpy(q, p, sizeof(q));
    q[2] = HB_HEADER_SIZE;
    q[3] = 0;
    q[51] = 2;
    // 无专用索引、无编号的空包都不能作为查询，也不能计为图像。
    assert(hb_receiver_feed(&r,q,sizeof(q),0,&f) == HB_INVALID);
    write32(q + 32, UINT32_MAX);
    assert(hb_receiver_feed(&r,q,sizeof(q),0,&f) == HB_INVALID);
    q[49] = 1;
    assert(hb_receiver_feed(&r,q,sizeof(q),100,&f) == HB_STATUS_QUERY);
    assert(!f->received && !f->bitmap[0] && hb_frame_take_ack(&r,f,100));
    assert(f->reply_query_id == 1 && !f->repeating_ack && f->status == HB_ACK_PARTIAL);
    assert(hb_ack_datagram_count(f) == 1);
    assert(hb_receiver_feed(&r,q,sizeof(q),101,&f) == HB_STATUS_QUERY);
    assert(!hb_frame_take_ack(&r,f,101) && f->query_count == 1);
    assert(hb_receiver_feed(&r,p,n,110,&f) == HB_STORED && !hb_frame_take_ack(&r,f,110));
    q[49] = 2;
    assert(hb_receiver_feed(&r,q,sizeof(q),200,&f) == HB_STATUS_QUERY);
    assert(hb_frame_take_ack(&r,f,200) && f->repeating_ack && f->bitmap[0] == 1);
    size_t length = hb_write_ack(ack, sizeof(ack), 71, f->status, f->bitmap, 3);
    hb_mark_query_reply(ack,length,f->reply_query_id);
    assert(ack[9] == 0x51 && ack[10] == 2 && !ack[11] && ack[48] == 1);
    for (unsigned i = 1; i <= 2; ++i) {
        n = repair_packet(p,71,i,1);
        assert(hb_receiver_feed(&r,p,n,201+i,&f) == (i == 2 ? HB_COMPLETE : HB_STORED));
        assert(hb_frame_take_ack(&r,f,201+i) == (i == 2));
        if (i == 2) assert(hb_ack_datagram_count(f) == 2);
        assert(!f->reply_query_id);
    }
    hb_frame_release_payload(f);
    q[50] = 1;
    assert(hb_receiver_feed(&r,q,sizeof(q),310,&f) == HB_STATUS_QUERY);
    assert(hb_frame_take_ack(&r,f,310) && f->status == HB_ACK_COMPLETE && f->repeating_ack);
    assert(hb_ack_datagram_count(f) == 2);
    HBAckControl control = {.sequence = 17};
    length = hb_write_b_ack(ack,sizeof(ack),f,&control);
    hb_mark_query_reply(ack,length,f->reply_query_id);
    assert(ack[9] == 0x51 && ack[10] == 2 && ack[11] == 1 && ack[12] == 17);
    assert(!f->bytes && !f->duplicate_original && !f->duplicate_repair && !f->tail_retry_count);
    assert(f->received == 3 && f->repaired_parts == 2 && f->query_count == 3);
    hb_receiver_reset(&r);
    puts("ACK status query, empty bitmap, missing tail and COMPLETE replay passed");
}

static void ack_datagram_counts(void) {
    HBFrame frame = {0};
    for (int marked = 0; marked <= 1; ++marked) {
        frame.info.single_repair = marked;
        frame.status = HB_ACK_PARTIAL;
        assert(hb_ack_datagram_count(&frame) == 1);
        frame.status = HB_ACK_DROP;
        assert(hb_ack_datagram_count(&frame) == 1);
        frame.status = HB_ACK_COMPLETE;
        assert(hb_ack_datagram_count(&frame) == (marked ? 2u : 1u));
    }
    puts("GXR double COMPLETE and legacy single ACK counts passed");
}

int main(void) {
    ack_datagram_counts();
    status_query_feedback();
    retry_until_complete();
    tail_retry_feedback();
    tail_only_feedback();
    single_repair();
    vehicle_tx_control();
    b_ack_control();
    fragment_tail_roundtrip();
    fragment_log();
    commands_and_ack(); reassembly(); ack_timing(); boundaries();
    puts("HiBooster wire / reassembly / malformed input tests passed");
    return 0;
}
