#include "HBProtocol.h"
#include <stdlib.h>
#include <stdio.h>
#include <string.h>

static uint16_t le16(const uint8_t *p) { return (uint16_t)(p[0] | ((uint16_t)p[1] << 8)); }
static uint32_t le32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}
static uint64_t le64(const uint8_t *p) { return le32(p) | ((uint64_t)le32(p + 4) << 32); }
static void put32(uint8_t *p, uint32_t n) {
    for (unsigned i = 0; i < 4; i++) p[i] = (uint8_t)(n >> (8 * i));
}

bool hb_parse_fragment(const uint8_t *data, size_t size, HBFragment *out) {
    if (!data || !out || size < HB_HEADER_SIZE || size > HB_HEADER_SIZE + HB_FRAGMENT_SIZE ||
        data[0] != 0x93 || data[1] != 1 || le16(data + 2) != size ||
        data[4] != 2 || data[5] != 2 || data[6] != 0 || data[7] != 1) return false;
    HBFragment f = {0};
    f.sequence = le64(data + 8);
    f.index = le32(data + 32);
    f.count = le32(data + 36);
    f.frame_size = le32(data + 40);
    f.width = le16(data + 44);
    f.height = le16(data + 46);
    f.quality = data[48];
    // 旧固件不带此标记，继续使用原有的多帧接收和 ACK 策略。
    f.single_repair = memcmp(data + 52, "GXR", 3) == 0 && data[55] <= 2;
    if (f.single_repair) f.repair_pass = data[55];
    if (!f.sequence || !f.frame_size || f.frame_size > HB_MAX_FRAME_SIZE ||
        !f.width || !f.height || f.width > 4096 || f.height > 4096 || f.quality > 100 ||
        f.count != (f.frame_size + HB_FRAGMENT_SIZE - 1) / HB_FRAGMENT_SIZE)
        return false;
    // 状态查询只有固定头。严格区分截断的图像包，查询不能占用任何分片位。
    if (size == HB_HEADER_SIZE) {
        if (!f.single_repair || f.repair_pass || data[51] != 2 || f.index != UINT32_MAX ||
            f.count > 32 || !le16(data + 49)) return false;
        f.status_query = true;
        f.retry_id = le16(data + 49);
        *out = f;
        return true;
    }
    if (f.index >= f.count || (f.single_repair && data[51] == 2)) return false;
    f.tail_retry = f.single_repair && f.repair_pass == 1 && data[51] == 1 && f.index == f.count - 1;
    if (f.tail_retry) f.retry_id = le16(data + 49);
    size_t offset = (size_t)f.index * HB_FRAGMENT_SIZE;
    size_t expected = f.frame_size - offset;
    if (expected > HB_FRAGMENT_SIZE) expected = HB_FRAGMENT_SIZE;
    if (size - HB_HEADER_SIZE != expected) return false;
    f.payload = data + HB_HEADER_SIZE;
    f.payload_size = expected;
    *out = f;
    return true;
}

void hb_write_command(uint8_t out[4], bool start) {
    if (!out) return;
    out[0] = 0xEF; out[1] = start ? 0 : 1; out[2] = 4; out[3] = 0;
}

static void write_ack_header(uint8_t *out, size_t size, uint8_t items) {
    out[0] = 0xEF; out[1] = 2;
    out[2] = (uint8_t)size; out[3] = (uint8_t)(size >> 8);
    out[4] = 2; out[5] = 2; out[7] = 1; out[8] = items;
}

static void write_ack_item(uint8_t *item, uint64_t sequence, uint32_t status, uint32_t length) {
    put32(item, (uint32_t)sequence);
    put32(item + 4, (uint32_t)(sequence >> 32));
    put32(item + 8, status);
    put32(item + 12, length);
}

/* B firmware compatibility from the recorded 108/124-byte ACKs. */
size_t hb_write_b_ack(uint8_t *out, size_t capacity, const HBFrame *f, const HBAckControl *control) {
    if (!f || !control) return 0;
    static const uint8_t footer[] = {0x00, 0x00, 0x19, 0x32, 0x08, 0x18, 0x00, 0x00};
    const uint64_t seq = f->info.sequence;
    const uint32_t count = f->info.count;
    if (!out || !seq || !count || count > HB_MAX_FRAGMENTS ||
        f->status < HB_ACK_PARTIAL || f->status > HB_ACK_DROP ||
        control->length > HB_B_CONTROL_MAX_SIZE || (control->length && !control->bytes)) return 0;

    const bool request_next = f->status == HB_ACK_COMPLETE && seq != UINT64_MAX;
    const size_t bitmap_size = f->status == HB_ACK_DROP ? 0 : 4 * ((count + 31) / 32);
    const size_t item_size = HB_ACK_ITEM_HEADER_SIZE + bitmap_size;
    const size_t size = HB_B_ACK_HEADER_SIZE + item_size +
                        (request_next ? HB_ACK_ITEM_HEADER_SIZE : 0);
    if (capacity < size) return 0;

    memset(out, 0, size);
    write_ack_header(out, size, request_next ? 2 : 1);
    put32(out + 12, control->sequence);
    if (control->length) {
        out[16] = (uint8_t)control->length;
        memcpy(out + HB_B_CONTROL_OFFSET, control->bytes, control->length);
    } else {
        /* B App sends an all-zero eight-byte control field when control is closed. */
        out[16] = 8;
    }
    memcpy(out + HB_B_ACK_SUFFIX_OFFSET, footer, sizeof(footer));

    uint8_t *item = out + HB_B_ACK_HEADER_SIZE;
    write_ack_item(item, seq, f->status, (uint32_t)item_size);
    uint8_t *bitmap = item + HB_ACK_ITEM_HEADER_SIZE;
    memset(bitmap, 0xff, bitmap_size);
    if (f->status == HB_ACK_PARTIAL) {
        const size_t bytes = (count + 7) / 8;
        memcpy(bitmap, f->bitmap, bytes);
        if (count % 8) bitmap[bytes - 1] |= (uint8_t)(0xffu << (count % 8));
    }
    if (request_next) write_ack_item(item + item_size, seq + 1, 3, HB_ACK_ITEM_HEADER_SIZE);

    return size;
}

size_t hb_write_ack(uint8_t *out, size_t capacity, uint64_t sequence,
                    HBAckStatus status, const uint8_t *bitmap, uint32_t count) {
    if (!out || !sequence || status < HB_ACK_PARTIAL || status > HB_ACK_DROP ||
        !count || count > HB_MAX_FRAGMENTS) return 0;
    size_t bits = status == HB_ACK_PARTIAL ? (count + 7) / 8 : 0;
    size_t size = 32 + 16 + bits;
    if (capacity < size || (bits && !bitmap)) return 0;
    memset(out, 0, size);
    write_ack_header(out, size, 1);
    write_ack_item(out + 32, sequence, status, (uint32_t)(16 + bits));
    if (bits) {
        memcpy(out + 48, bitmap, bits);
        if (count % 8) out[size - 1] &= (uint8_t)((1u << (count % 8)) - 1);
    }
    return size;
}

void hb_mark_query_reply(uint8_t *ack, size_t size, uint16_t query_id) {
    if (!query_id || !ack || size < 32) return;
    ack[9] = 0x51;
    ack[10] = (uint8_t)query_id;
    ack[11] = (uint8_t)(query_id >> 8);
}

void hb_frame_release_payload(HBFrame *frame) {
    if (frame) { free(frame->bytes); frame->bytes = NULL; }
}

void hb_receiver_reset(HBReceiver *r) {
    if (!r) return;
    for (unsigned i = 0; i < HB_FRAME_SLOTS; i++) hb_frame_release_payload(&r->frames[i]);
    memset(r, 0, sizeof(*r));
}

static void drop_if_obsolete(HBReceiver *r, HBFrame *frame, uint64_t now) {
    if (!frame->used || frame->status != HB_ACK_PARTIAL) return;
    // 避免迟到的尾片让过期图像重新进入显示队列。
    if (frame->info.single_repair) return;
    if (frame->info.sequence >= r->newest_complete &&
        (now < frame->created_ms || now - frame->created_ms < HB_FRAME_TIMEOUT_MS)) return;
    frame->status = HB_ACK_DROP;
    frame->terminal_pending = true;
    hb_frame_release_payload(frame);
    r->dropped++;
}

HBResult hb_receiver_feed(HBReceiver *r, const uint8_t *data, size_t size,
                          uint64_t now, HBFrame **out) {
    if (out) *out = NULL;
    HBFragment f;
    if (!r || !out) return HB_INVALID;
    r->evicted.sequence = 0;
    if (!hb_parse_fragment(data, size, &f)) return HB_INVALID;
    if (f.sequence <= r->retired_through) return HB_OLD;
    if (f.single_repair) {
        // 板端已推进就立即丢弃未收齐的旧图，不再发送 DROP 或给旧片分配缓存。
        if (f.sequence < r->newest_fragment) return HB_OLD;
        if (f.sequence > r->newest_fragment) {
            for (unsigned i = 0; i < HB_FRAME_SLOTS; i++) {
                HBFrame *old = &r->frames[i];
                if (!old->used) continue;
                if (old->status == HB_ACK_PARTIAL) {
                    r->evicted = old->info;
                    r->dropped++;
                }
                hb_frame_release_payload(old);
                old->used = false;
            }
            r->retired_through = f.sequence - 1;
        }
    }
    HBFrame *slot = NULL, *oldest = NULL;
    for (unsigned i = 0; i < HB_FRAME_SLOTS; i++) {
        HBFrame *p = &r->frames[i];
        if (p->used && p->info.sequence == f.sequence) { slot = p; break; }
        if (!p->used) slot = p;
        else if (!oldest || p->info.sequence < oldest->info.sequence) oldest = p;
    }
    if (slot && slot->used) {
        HBFragment *a = &slot->info;
        if (a->frame_size != f.frame_size || a->count != f.count || a->width != f.width ||
            a->height != f.height || a->quality != f.quality ||
            a->single_repair != f.single_repair) return HB_INVALID;
    } else {
        // 已缓存的终态仍可重发确认，首次迟到的旧帧不再分配 JPEG 缓冲。
        if (f.sequence < r->newest_complete) return HB_OLD;
        if (!slot) {
            if (f.sequence < oldest->info.sequence) return HB_OLD;
            slot = oldest;
            r->retired_through = slot->info.sequence;
            if (slot->status == HB_ACK_PARTIAL) {
                r->evicted = slot->info;
                r->dropped++;
            }
            hb_frame_release_payload(slot);
        }
        memset(slot, 0, sizeof(*slot));
        slot->bytes = malloc(f.frame_size);
        if (!slot->bytes) return HB_NO_MEMORY;
        slot->used = true; slot->info = f; slot->info.payload = NULL;
        slot->created_ms = now; slot->status = HB_ACK_PARTIAL;
    }
    *out = slot;
    if (f.sequence > r->newest_fragment) r->newest_fragment = f.sequence;
    drop_if_obsolete(r, slot, now);
    if (f.status_query) {
        // 即使首发全部丢失也能按空位图请求整帧。已收齐时仅回确认。
        if (slot->last_query_id != f.retry_id) {
            slot->query_count++;
            slot->last_query_id = slot->pending_query_id = f.retry_id;
        }
        return HB_STATUS_QUERY;
    }
    if (f.tail_retry && (!slot->tail_retry_count || f.retry_id != slot->last_retry_id)) {
        // 已释放的 JPEG 仍保留收齐状态。COMPLETE 丢失时只回确认，不重复显示。
        slot->tail_retry_count++;
        slot->last_retry_id = f.retry_id;
        if (slot->status == HB_ACK_COMPLETE ? !slot->terminal_pending : slot->partial_sent)
            slot->repeat_pending = true;
    }
    if (slot->status != HB_ACK_PARTIAL || (slot->bitmap[f.index / 8] & (1u << (f.index % 8)))) {
        if (f.single_repair) {
            slot->duplicate_bitmap[f.index / 8] |= (uint8_t)(1u << (f.index % 8));
            if (f.repair_pass) slot->duplicate_repair++;
            else slot->duplicate_original++;
        } else if (slot->status != HB_ACK_PARTIAL) {
            slot->terminal_pending = true;
        }
        return HB_DUPLICATE;
    }
    uint8_t *destination = slot->bytes + (size_t)f.index * HB_FRAGMENT_SIZE;
    memcpy(destination, f.payload, f.payload_size);
    // 解析已保证至少有一个 JPEG 字节。通过去重后仅还原新写入的分片，保留原始报文。
    if (r->restore_fragment_tail) destination[f.payload_size - 1] ^= 0xAA;
    slot->bitmap[f.index / 8] |= (uint8_t)(1u << (f.index % 8));
    slot->received++;
    // 只统计实际填入空位的补发片，排除重复副本及迟到的首发片。
    if (f.repair_pass) {
        slot->repaired_parts++;
        slot->repaired_bitmap[f.index / 8] |= (uint8_t)(1u << (f.index % 8));
    }
    if (slot->received == f.count) {
        slot->completed_ms = now;
        slot->status = HB_ACK_COMPLETE;
        slot->terminal_pending = true;
        r->newest_complete = f.sequence;
        hb_receiver_expire(r, now);
        return HB_COMPLETE;
    }
    // 旧固件仍按尾片或空闲时间请求。GXR 帧只检查尾片位，不启动补片计时。
    if (!f.single_repair && !slot->partial_sent)
        slot->next_ack_ms = f.index == f.count - 1 ? now : now + HB_PARTIAL_RETRY_MS;
    return HB_STORED;
}

void hb_receiver_expire(HBReceiver *r, uint64_t now) {
    if (!r) return;
    for (unsigned i = 0; i < HB_FRAME_SLOTS; i++) drop_if_obsolete(r, &r->frames[i], now);
}

bool hb_frame_take_ack(HBReceiver *r, HBFrame *frame, uint64_t now) {
    if (!r || !frame || !frame->used) return false;
    drop_if_obsolete(r, frame, now);
    frame->reply_query_id = frame->pending_query_id;
    frame->pending_query_id = 0;
    if (frame->reply_query_id && (frame->status == HB_ACK_COMPLETE ? !frame->terminal_pending : frame->partial_sent))
        frame->repeat_pending = true;
    frame->repeating_ack = frame->repeat_pending && !frame->terminal_pending;
    frame->repeat_pending = false;
    if (frame->repeating_ack) return true;
    if (frame->status == HB_ACK_PARTIAL) {
        if (frame->info.single_repair) {
            // 平时等待尾片，只有板端明确查询时才提前报告缺尾片。
            if (frame->partial_sent || !frame->info.count) return false;
            uint32_t tail = frame->info.count - 1;
            if (!frame->reply_query_id && !(frame->bitmap[tail / 8] & (1u << (tail % 8)))) return false;
        } else {
            if (now < frame->next_ack_ms) return false;
            frame->next_ack_ms = now + HB_PARTIAL_RETRY_MS;
        }
        if (!frame->partial_sent)
            memcpy(frame->first_request_bitmap, frame->bitmap, sizeof(frame->bitmap));
        frame->partial_sent = true;
    } else {
        if (frame->info.single_repair && !frame->terminal_pending) return false;
        // 仅在最新帧结束后迟迟未见下一帧时定时重发终态。
        if (!frame->terminal_pending &&
            (frame->info.sequence != r->newest_fragment || now < frame->next_ack_ms)) return false;
        frame->terminal_pending = false;
        frame->next_ack_ms = now + HB_ADVANCE_RETRY_MS;
    }
    return true;
}

unsigned hb_ack_datagram_count(const HBFrame *frame) {
    // 仅对 GXR 的收齐确认双发，避免旧板把扩展 ACK 中的串口数据输出两次。
    return frame->info.single_repair && frame->status == HB_ACK_COMPLETE ? 2u : 1u;
}

uint64_t hb_expected_sequence(const HBReceiver *r) {
    if (!r) return 0;
    // 新帧可与正在补片的旧帧并行，优先显示最早尚未结束的帧。
    uint64_t pending = 0;
    for (unsigned i = 0; i < HB_FRAME_SLOTS; ++i) {
        const HBFrame *f = &r->frames[i];
        if (f->used && f->status == HB_ACK_PARTIAL && (!pending || f->info.sequence < pending))
            pending = f->info.sequence;
    }
    if (pending) return pending;
    return r->newest_fragment && r->newest_fragment < UINT64_MAX ? r->newest_fragment + 1 : 0;
}

void hb_fragment_ranges(char out[HB_INDEX_TEXT_SIZE], const uint8_t *bitmap, uint32_t count, bool received) {
    out[0] = 0;
    if (!bitmap || count > HB_MAX_FRAGMENTS) return;
    size_t used = 0;
    for (uint32_t i = 0; i < count;) {
        if (((bitmap[i / 8] >> (i % 8)) & 1u) != received) { ++i; continue; }
        uint32_t first = i++;
        while (i < count && ((bitmap[i / 8] >> (i % 8)) & 1u) == received) ++i;
        // 每个序号至多三位，连接符和逗号共用每个序号预留的一位。
        int n = snprintf(out + used, HB_INDEX_TEXT_SIZE - used, "%s%u", used ? "," : "", (unsigned)first);
        if (n < 0 || (size_t)n >= HB_INDEX_TEXT_SIZE - used) return;
        used += (size_t)n;
        if (i > first + 1) {
            n = snprintf(out + used, HB_INDEX_TEXT_SIZE - used, "-%u", (unsigned)(i - 1));
            if (n < 0 || (size_t)n >= HB_INDEX_TEXT_SIZE - used) return;
            used += (size_t)n;
        }
    }
}
