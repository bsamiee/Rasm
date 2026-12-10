#pragma once

#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/shader_types.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Phosphor_mask_parameters {
    float gap;
    packed_float2 period;
} Phosphor_mask_parameters;

typedef struct Raster_parameters {
    int32_t lines;
    uint32_t interlaced;
    int64_t count;
    packed_float2 beam;
    Phosphor_mask_parameters mask;
    float pitch;
    float strength;
    float depth;
} Raster_parameters;

typedef struct Snow_parameters {
    int32_t lines;
    float length;
    float amount;
    float density;
    float hum;
    float hum_phase;
    packed_float3 luma;
    rasm_metal_seed_parameters seed;
} Snow_parameters;

typedef struct Cross_color_parameters {
    rasm_metal_table_texture lowpass;
    float subcarrier;
    float phase;
    float advance;
    int32_t lines;
    uint32_t alternates;
    uint32_t odd;
    float amount;
} Cross_color_parameters;

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto scanline(const uint row, const int32_t lines, const uint height) -> uint { return row * (uint(lines) / height) + row * (uint(lines) % height) / height; }
#endif
