#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#ifdef __METAL_VERSION__
#include "sky.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { ocean_bands = 3, ocean_maps = ocean_bands + (ocean_bands + 1) / 2 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct shader_ocean_surface {
    metal_camera_parameters camera;
    simd_float3 sizes MEANING("Sides the spectrum was drawn for, in meters");
    simd_float3 observer MEANING("Eye in meters: across, along and up from the mean surface. Below zero looks from under water");
    simd_float3 sun MEANING("Unit direction toward the sun, y up");
    simd_float3 water PARAMETER("1", 0.0F, 1.0F, "Color of deep water under an even sky, seen from straight above");
    simd_float3 bed PARAMETER("1", 0.0F, 1.0F, "Color of the ground under the water");
    simd_float3 foam PARAMETER("1", 0.0F, 1.0F, "Color of fresh foam");
    simd_float3 absorption PARAMETER("1/m", 0.0F, 100.0F, "Loss of light along a meter of water. Clear sea takes 0.27, 0.057 and 0.01") USUAL(0.01F, 1.0F);
    simd_float2 breaking PARAMETER("1", 0.0F, 10.0F, "Squeeze of the surface at which foam starts and is full");
    float sunlight PARAMETER("W/m2", 0.0F, __FLT_MAX__, "Light of the sun without a sky");
    float foam_coverage PARAMETER("1", 0.0F, 1.0F, "Share of the water breaking crests cover");
    float roughness PARAMETER("1", 0.0F, 1.0F, "Roughness of ripples no wave map holds");
    float refractive_index PARAMETER("1", 1.0F, 2.0F, "Index of the water. 1.333 for fresh, 1.34 for salt");
    float depth PARAMETER("m", 0.01F, __FLT_MAX__, "Depth of the bed");
    float horizon PARAMETER("1", 0.0F, 1.0F, "Sine of the angle under the horizon where water fades into the sky");
    float asymmetry PARAMETER("1", -0.95F, 0.95F, "Lean of light scattered in the water. Higher ones light crests between the eye and the sun") USUAL(0.3F, 0.8F);
    float foam_scale PARAMETER("m", 0.001F, 100.0F, "Width of the holes that open in old foam") USUAL(0.05F, 1.0F);
    float foam_relief PARAMETER("m", 0.0F, 10.0F, "Thickness of fresh foam") USUAL(0.0F, 0.1F);
    metal_display_encoding encoding;
} shader_ocean_surface;

static_assert(sizeof(shader_ocean_surface) == 320U && alignof(shader_ocean_surface) == 16U);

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
