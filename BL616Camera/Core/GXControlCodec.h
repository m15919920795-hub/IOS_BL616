#ifndef GX_CONTROL_CODEC_H
#define GX_CONTROL_CODEC_H

#include <stdint.h>
#include <stddef.h>
#include <string.h>

enum {
    GXControlVehicleTX = 0x99,
    GXVehicleTXMaxBytes = 128,
    GXControlFrameOverhead = 6,
    GXControlPayloadOffset = 5,
};

// 仅接受完整的十六进制字节，可连续输入或用空白分隔。
static inline size_t GXVehicleTXParseHex(const char *text, size_t length,
                                         uint8_t output[GXVehicleTXMaxBytes]) {
    size_t count = 0;
    int high = -1;
    for (size_t i = 0; i < length; ++i) {
        unsigned char c = (unsigned char)text[i];
        if (c == ' ' || c == '\t' || c == '\r' || c == '\n') {
            if (high >= 0) return 0;
            continue;
        }
        int digit;
        if (c >= '0' && c <= '9') digit = c - '0';
        else if (c >= 'A' && c <= 'F') digit = c - 'A' + 10;
        else if (c >= 'a' && c <= 'f') digit = c - 'a' + 10;
        else return 0;
        if (high < 0) {
            high = digit;
        } else {
            if (count == GXVehicleTXMaxBytes) return 0;
            output[count++] = (uint8_t)((high << 4) | digit);
            high = -1;
        }
    }
    return high < 0 ? count : 0;
}

static inline uint8_t GXControlChecksum(const uint8_t *bytes, size_t length) {
    uint8_t result = 0;
    for (size_t index = 2; index + 1 < length; index++) result ^= bytes[index];
    return result;
}

// 长度字段含校验字节。车控 TX 序号固定为 00，每次调用只组一个数据报。
static inline size_t GXControlEncodeFrame(uint8_t *out, size_t capacity, uint8_t sequence,
                                          uint8_t command, const uint8_t *payload, size_t count) {
    if (!out || !payload || !count || count > GXVehicleTXMaxBytes ||
        capacity < count + GXControlFrameOverhead) return 0;
    size_t length = count + GXControlFrameOverhead;
    out[0] = 0xcc;
    out[1] = 0x5a;
    out[2] = command == GXControlVehicleTX ? 0 : sequence;
    out[3] = command;
    out[4] = (uint8_t)(count + 1);
    memcpy(out + GXControlPayloadOffset, payload, count);
    out[length - 1] = GXControlChecksum(out, length);
    return length;
}

#endif
