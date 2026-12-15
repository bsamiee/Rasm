#pragma once

#include <stdint.h>

#include "rhino/interactive/lists/scalars.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_format_kind : uint32_t {
    rasm_rhino_format_kind_length,
    rasm_rhino_format_kind_angle,
    rasm_rhino_format_kind_number,
    rasm_rhino_format_kind_split,
    rasm_rhino_format_kind_item
} rasm_rhino_format_kind;

// --- [MODELS] --------------------------------------------------------------------------

#pragma clang diagnostic push
#pragma clang diagnostic error "-Wpadded"

typedef struct rasm_rhino_piece {
    double radix;
    rasm_rhino_range separator;
    int32_t padding;
    uint32_t reserved;
} rasm_rhino_piece;

typedef struct rasm_rhino_format {
    double factor;
    rasm_rhino_range items;
    rasm_rhino_range pieces;
    rasm_rhino_range suffix;
    rasm_rhino_range unset;
    int32_t digits;
    int32_t dimension;
    rasm_rhino_format_kind kind;
    rasm_rhino_angle_format angle;
    uint8_t reserved[3];
} rasm_rhino_format;

#pragma clang diagnostic pop

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
