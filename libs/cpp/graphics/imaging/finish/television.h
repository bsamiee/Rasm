#pragma once

#include "../../shading/hash.h"
#include "../../shading/primitives.h"
#include "../../shading/varying.h"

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
    metal_varying_parameters density;
    int32_t lines;
    float length;
    float amount;
    float hum;
    float hum_phase;
    packed_float3 luma;
    metal_seed_parameters seed;
    uint32_t pad;
} Snow_parameters;

typedef struct Cross_color_parameters {
    metal_table_texture lowpass;
    float subcarrier;
    float phase;
    float advance;
    int32_t lines;
    uint32_t alternates;
    uint32_t odd;
    float amount;
} Cross_color_parameters;

typedef struct Video_sync {
    float interlace;
    float jitter;
    float wrinkle;
    float wrinkle_band;
    float switching;
    float switch_band;
    float crest;
    float bounce;
    int32_t lines;
    metal_seed_parameters seed;
} Video_sync;

static_assert(sizeof(Phosphor_mask_parameters) == 12U && alignof(Phosphor_mask_parameters) == 4U);
static_assert(sizeof(Raster_parameters) == 48U && alignof(Raster_parameters) == 8U);
static_assert(sizeof(Snow_parameters) == 64U && alignof(Snow_parameters) == 8U);
static_assert(sizeof(Cross_color_parameters) == 40U && alignof(Cross_color_parameters) == 8U);
static_assert(sizeof(Video_sync) == 48U && alignof(Video_sync) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto scanline(const uint row, const int32_t lines, const uint height) -> uint { return row * (uint(lines) / height) + row * (uint(lines) % height) / height; }
#endif
