#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef uint32_t rasm_rhino_pixel_format;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_color {
    uint32_t argb;
} rasm_rhino_color;

typedef struct rasm_rhino_screen_point {
    int32_t x;
    int32_t y;
} rasm_rhino_screen_point;

typedef struct rasm_rhino_region {
    int32_t x;
    int32_t y;
    int32_t width;
    int32_t height;
} rasm_rhino_region;

typedef struct rasm_rhino_pixels {
    void* _Nullable data;
    size_t length;
    size_t stride;
    rasm_rhino_region region;
    rasm_rhino_pixel_format format;
    uint32_t pixel_size;
    bool bottom_up;
    uint8_t reserved[7];
} rasm_rhino_pixels;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
