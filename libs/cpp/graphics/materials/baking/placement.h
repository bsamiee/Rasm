#pragma once

#ifdef __METAL_VERSION__

#include "graphics/imaging/relief/domain.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/location.h"
#include "region.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Raster_place {
    float2 at;
    metal::float2x2 steps = metal::float2x2(1.0F);

    static auto of(const Surface_location within, const constant Material_region& region) -> Raster_place {
        const float scale = safe_div(1.0F, region.texel);
        const float2 repeats(extent_of(region) * uint2(region.continued.x, region.continued.y));
        return {within.point.xy * scale - repeats, metal::float2x2(within.dx.xy * scale, within.dy.xy * scale)};
    }

    auto texel(const Relief_domain domain, const uint2 extent) const -> uint2 { return uint2(metal::max(texel_index(domain, int2(metal::floor(at)), extent), int2(0))); }

    auto beside() const -> float2 { return metal::fract(at) - 0.5F; }

    auto seen(const Dual<2> field) const -> Dual<2> { return field.pulled_back(steps); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto within(const Surface_location at, const constant Material_region& region) -> Surface_location {
    const float4 back = float4(region.turn) * float4(-1.0F, -1.0F, -1.0F, 1.0F);
    return {rotated(back, at.point - float3(region.origin)), rotated(back, at.dx), rotated(back, at.dy), metal::float3x3(0.0F), metal::float2x3(rotated(back, at.sides[0]), rotated(back, at.sides[1]))};
}

static inline auto raster_place(const uint2 pixel, const Surface_location site, const constant Material_region& region) -> Raster_place {
    return region.moved != 0U ? Raster_place::of(within(site, region), region) : Raster_place{shading::sample_position(pixel)};
}

static inline auto placed(const Surface_location at, const constant Material_region& region) -> Surface_location {
    const auto turned = [&](const float3 step) { return rotated(region.turn, step); };
    return {turned(at.point) + float3(region.origin), turned(at.dx), turned(at.dy), metal::float3x3(0.0F), metal::float2x3(turned(at.sides[0]), turned(at.sides[1]))};
}

static inline auto planar(const float3 point, const float width) -> Surface_location { return {point, float3(width, 0.0F, 0.0F), float3(0.0F, width, 0.0F)}; }

static inline auto period_of(const constant Material_region& region) -> Pattern_period {
    const float2 length = region.texel * metal::select(float2(0.0F), float2(extent_of(region)), wraps(region.domain, metal_wrap_mode_code_periodic));
    return {length, region.stretch};
}

static inline auto tiled(const Surface_location at, const constant Material_region& region) -> Surface_location {
    const float2 length = period_of(region).length;
    const auto side = [&](const float3 way) { return rotated(region.turn, way); };
    return with<&Surface_location::sides>(at, metal::float2x3(side(float3(length.x, 0.0F, 0.0F)), side(float3(0.0F, length.y, 0.0F))));
}

#endif
