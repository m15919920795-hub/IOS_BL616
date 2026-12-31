#ifndef HB_PROTOCOL_H
#define HB_PROTOCOL_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

enum { HB_HEADER_SIZE = 56, HB_FRAGMENT_SIZE = 1024,
       HB_MAX_FRAME_SIZE = 512 * 1024, HB_MAX_FRAGMENTS = 512,
       HB_BITMAP_SIZE = HB_MAX_FRAGMENTS / 8, HB_FRAME_SLOTS = 4,
       HB_FIRST_PARTIAL_MS = 50, HB_PARTIAL_RETRY_MS = 12, HB_ADVANCE_RETRY_MS = 80, HB_FRAME_TIMEOUT_MS = 100,
       HB_B_ACK_HEADER_SIZE = 88,
       HB_B_CONTROL_OFFSET = 18, HB_B_ACK_SUFFIX_OFFSET = 80,
       HB_B_CONTROL_MAX_SIZE = HB_B_ACK_SUFFIX_OFFSET - HB_B_CONTROL_OFFSET,
       HB_ACK_ITEM_HEADER_SIZE = 16,
       HB_ACK_MAX_SIZE = HB_B_ACK_HEADER_SIZE + 2 * HB_ACK_ITEM_HEADER_SIZE + HB_BITMAP_SIZE };

typedef enum { HB_ACK_PARTIAL = 0, HB_ACK_COMPLETE = 1, HB_ACK_DROP = 2 } HBAckStatus;
typedef struct {
    uint64_t sequence;
    uint32_t index, count, frame_size;
    uint16_t width, height;
    uint8_t quality;
    bool single_repair, tail_retry, status_query;
    uint16_t retry_id; // V0.7.9 的重发尾片编号或 V0.7.10 的状态查询编号。
    uint8_t repair_pass; // 0 首发，1 和 2 为同一次请求的两轮补片
    const uint8_t *payload;
    size_t payload_size;
} HBFragment;

bool hb_parse_fragment(const uint8_t *data, size_t size, HBFragment *out);
void hb_write_command(uint8_t out[4], bool start);
size_t hb_write_ack(uint8_t *out, size_t capacity, uint64_t sequence,
                    HBAckStatus status, const uint8_t *bitmap, uint32_t fragment_count);

typedef struct {
    bool used;
    HBFragment info;
    uint8_t *bytes;
    uint8_t bitmap[HB_BITMAP_SIZE];
    uint32_t received, repaired_parts;
    uint64_t created_ms, next_ack_ms, completed_ms;
    // 新版分片按实际填入的来源统计。重复包只累计次数，不覆盖已收到的内容。
    uint8_t repaired_bitmap[HB_BITMAP_SIZE], duplicate_bitmap[HB_BITMAP_SIZE];
    uint32_t duplicate_original, duplicate_repair;
    bool partial_sent, terminal_pending;
    // 每轮只生成一次最新状态，发送份数由 hb_ack_datagram_count 决定。
    uint32_t tail_retry_count;
    uint16_t last_retry_id;
    uint32_t query_count;
    uint16_t last_query_id, pending_query_id, reply_query_id;
    bool repeat_pending, repeating_ack;
    // 保存首次请求时的接收位图，诊断迟到分片。重复确认不重复计入收齐帧数。
    bool terminal_logged;
    uint8_t first_request_bitmap[HB_BITMAP_SIZE];
    HBAckStatus status;
} HBFrame;

typedef struct {
    const uint8_t *bytes;
    size_t length;
    uint32_t sequence;
} HBAckControl;

// B 固件串口透传。调度仍由 hb_frame_take_ack 管理。
size_t hb_write_b_ack(uint8_t *out, size_t capacity, const HBFrame *frame, const HBAckControl *control);

typedef struct {
    HBFrame frames[HB_FRAME_SLOTS];
    uint64_t retired_through, newest_fragment, newest_complete;
    HBFragment evicted;
    bool restore_fragment_tail;
    uint64_t dropped;
} HBReceiver;
typedef enum { HB_INVALID, HB_STORED, HB_DUPLICATE, HB_COMPLETE, HB_OLD, HB_NO_MEMORY, HB_STATUS_QUERY } HBResult;

// 仅在回答无图像负载的状态查询时，向 ACK 保留字段写入查询标记和编号。
void hb_mark_query_reply(uint8_t *ack, size_t size, uint16_t query_id);
void hb_receiver_reset(HBReceiver *receiver);
HBResult hb_receiver_feed(HBReceiver *receiver, const uint8_t *data, size_t size,
                          uint64_t now_ms, HBFrame **frame);
void hb_receiver_expire(HBReceiver *receiver, uint64_t now_ms);
// 收包后和定时检查时调用。返回 true 时立即发送该帧当前的 ACK。
bool hb_frame_take_ack(HBReceiver *receiver, HBFrame *frame, uint64_t now_ms);
// 同一次反馈的 UDP 数据报数量，普通 ACK 和扩展 ACK 共用。
unsigned hb_ack_datagram_count(const HBFrame *frame);
// 位图从 0 开始编号，最后一个字节的填充位不计入缺片。
enum { HB_INDEX_TEXT_SIZE = 4 * HB_MAX_FRAGMENTS + 1 };
void hb_fragment_ranges(char out[HB_INDEX_TEXT_SIZE], const uint8_t *bitmap, uint32_t count, bool received);
// 序号由板端给出。首片之前无法推算下一帧，返回 0。
uint64_t hb_expected_sequence(const HBReceiver *receiver);
/* After copying a completed JPEG, keep the COMPLETE tombstone for retransmits. */
void hb_frame_release_payload(HBFrame *frame);

#endif
