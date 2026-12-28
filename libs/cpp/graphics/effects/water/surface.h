#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { effect_water_most_bands = 6, effect_water_band_planes = 2 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct effect_water_bands {
    float sizes MEANING("Side of the square each band of waves repeats over, in meters, longest first")[effect_water_most_bands];
    packed_float3 slopes MEANING("Variance of the slopes along x and along z in each band, then what the two share")[effect_water_most_bands];
    packed_float3 finer MEANING("The same for the waves too short for every band");
    uint32_t count MEANING("Bands in use, 0 where nothing has chosen them");
} effect_water_bands;

static_assert(sizeof(effect_water_bands) == 112U && alignof(effect_water_bands) == 4U);
static_assert(__builtin_offsetof(effect_water_bands, slopes) == 24U && __builtin_offsetof(effect_water_bands, finer) == 96U);

#ifdef __METAL_VERSION__

struct Water_relief {
    float3 displacement;
    float2 slope;
    float3 stretch;

    static auto of(const float4 raised, const float4 turned) -> Water_relief { return {raised.xyz, turned.xy, float3(turned.zw, raised.w)}; }

    friend auto operator+(const Water_relief first, const Water_relief second) -> Water_relief {
        return {first.displacement + second.displacement, first.slope + second.slope, first.stretch + second.stretch};
    }

    friend auto operator*(const float share, const Water_relief relief) -> Water_relief { return {share * relief.displacement, share * relief.slope, share * relief.stretch}; }

    auto normal() const -> float3 {
        const float3 along(1.0F + stretch.x, slope.x, stretch.z);
        const float3 across(stretch.z, slope.y, 1.0F + stretch.y);
        return safe_normalize(metal::cross(across, along));
    }

    auto least_stretch() const -> float { return 1.0F + 0.5F * (stretch.x + stretch.y) - metal::length(float2(0.5F * (stretch.x - stretch.y), stretch.z)); }
};

#endif
