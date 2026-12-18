#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// Channel layout and precision. Transfer and alpha association come from the image producer.
typedef enum rhino_pixel_format : uint32_t { rhino_pixel_format_rgba32f, rhino_pixel_format_rgba16f, rhino_pixel_format_rgba8, rhino_pixel_format_bgra8 } rhino_pixel_format;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rhino_color {
    uint32_t argb;
} rhino_color;

typedef struct rhino_screen_point {
    int32_t x;
    int32_t y;
} rhino_screen_point;

typedef struct rhino_region {
    int32_t x;
    int32_t y;
    int32_t width;
    int32_t height;
} rhino_region;

typedef struct rhino_pixels {
    void* _Nullable data;
    size_t length;
    size_t stride;
    rhino_region region;
    rhino_pixel_format format;
    uint32_t pixel_size;
    bool bottom_up;
    uint8_t reserved[7];
} rhino_pixels;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
