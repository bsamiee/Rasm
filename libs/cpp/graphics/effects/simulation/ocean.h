#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { ocean_bands = 3, ocean_maps = ocean_bands + (ocean_bands + 1) / 2, ocean_radix = 16, ocean_longest_side = 1024 };

typedef enum ocean_constant : uint32_t { ocean_constant_side } ocean_constant;

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ocean_sea {
    packed_float3 sizes PARAMETER("m", 0.0F, __FLT_MAX__, "Side of the square each band repeats over, from ripples to swell");
    packed_float2 wind PARAMETER("m/s", -100.0F, 100.0F, "Wind 10 m above the water");
    float fetch PARAMETER("m", 1.0F, __FLT_MAX__, "Distance over which the wind has blown") USUAL(1e3F, 1e6F);
    float depth PARAMETER("m", 0.01F, __FLT_MAX__, "Depth of the water");
    float minimum_wind_speed PARAMETER("m/s", 0.01F, 100.0F, "Least wind the waves answer to");
    float peak_enhancement PARAMETER("1", 1.0F, 20.0F, "How much a young sea gathers at its main wavelength") USUAL(1.0F, 7.0F);
    float directional_spread PARAMETER("1", 0.0F, 1000.0F, "Power of the cosine that narrows waves to the wind. 0 sends them everywhere") USUAL(0.0F, 30.0F);
    float isotropic_share PARAMETER("1", 0.0F, 1.0F, "Share of the waves that runs in every direction");
    uint32_t seed MEANING("Draw of the waves");
} ocean_sea;

typedef struct ocean_motion {
    packed_float3 sizes PARAMETER("m", 0.0F, __FLT_MAX__, "Sides the spectrum was drawn for");
    packed_float2 time PARAMETER("s", -__FLT_MAX__, __FLT_MAX__, "Time, and the part of it the first value rounds away");
    float choppiness PARAMETER("1", 0.0F, 2.0F, "How far water moves toward the crests") USUAL(0.0F, 1.2F);
} ocean_motion;

typedef struct ocean_crests {
    packed_float3 sizes PARAMETER("m", 0.0F, __FLT_MAX__, "Sides the spectrum was drawn for");
    packed_float2 displacement PARAMETER("m", -__FLT_MAX__, __FLT_MAX__, "Way the foam drifted since the last frame");
    packed_float2 breaking PARAMETER("1", 0.0F, 10.0F, "Squeeze of the surface at which foam starts and is full");
    float retention PARAMETER("1", 0.0F, 1.0F, "Share of the last foam that is left");
} ocean_crests;

static_assert(sizeof(ocean_sea) == 48U && alignof(ocean_sea) == 4U && __builtin_offsetof(ocean_sea, fetch) == 20U);
static_assert(sizeof(ocean_motion) == 24U && sizeof(ocean_crests) == 32U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

struct Ocean_relief {
    float2 slope;
    float compression;
    float2 chop;
    float height;

    template <typename Read>
    static auto of(const uint band, const Read read) -> Ocean_relief {
        const float4 joined = read(band);
        const float4 paired = read(ocean_bands + band / 2U);
        const float2 own = (band & 1U) != 0U ? paired.zw : paired.xy;
        return {float2(joined.w, own.x), own.y, joined.yz, joined.x};
    }
};

#endif
