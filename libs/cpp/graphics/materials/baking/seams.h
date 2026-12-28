#pragma once

#ifdef __METAL_VERSION__

#include "graphics/materials/bake.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/texel.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/primitives.h"
#include "region.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Cut_step {
    float total;
    uint move;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CLOSING]

static inline auto seam_coordinates(const constant Material_region& region, const uint2 pixel) -> uint2 { return region.axis == 0U ? pixel : pixel.yx; }

template <typename Cut>
static inline auto seam_weight(const Cut cut, const constant Material_region& region, const uint2 pixel) -> Dual<2> {
    const uint2 place = seam_coordinates(region, continued_pixel(region, pixel));
    const uint last = region.cut.y - 1U;
    const uint along = metal::min(place.y, last);
    const uint2 ends(metal::max(along, 1U) - 1U, metal::min(along + 1U, last));
    const auto crossed = [&] {
        const float2 slope(1.0F, -safe_div(cut(ends.y) - cut(ends.x), float(ends.y - ends.x)));
        return saturate(Dual<2>(float(place.x) + 0.5F - cut(along), region.axis == 0U ? slope : slope.yx) * (1.0F / region.feather) + 0.5F);
    };
    return place.x < region.cut.x ? crossed() : Dual<2>(1.0F);
}

// --- [CUTTING]

[[gnu::always_inline]] static inline auto seam_cost(const Surface_state own, const Surface_state continuation, const constant Material_region& region) -> float {
    const material_texel a = texel_of(own, 1.0F);
    const material_texel b = texel_of(continuation, 1.0F);
    const auto squared = [](const auto difference) { return metal::length_squared(float4(difference)); };
    const float step = (a.coat_height - b.coat_height) / (region.feather * region.placement.texel);
    return squared(a.surface.base * a.surface.base.a - b.surface.base * b.surface.base.a) + squared(a.surface.conductor - b.surface.conductor)
           + squared(float4(float2(a.coat_slope) - float2(b.coat_slope), step, a.surface.roughness - b.surface.roughness));
}

template <typename Before>
static inline auto cut_step(const constant Material_region& region, const uint row, const uint column, const float cost, const Before before) -> Cut_step {
    const uint width = region.cut.x;
    const uint last = region.cut.y - 1U;
    const uint middle = width / 2U;
    const float3 near(before(metal::max(column, 1U) - 1U), before(column), before(metal::min(column + 1U, width - 1U)));
    const float least = metal::min3(near.x, near.y, near.z);
    const uint reach = metal::min3(row, last - row, middle - region.margin);
    return {metal::absdiff(column, middle) > reach ? FLT_MAX : least + cost, near.y == least ? 1U : near.x == least ? 0U : 2U};
}

static inline auto cut_column(const constant Material_region& region, const uint column, const uint move) -> uint { return metal::min(column + move - 1U, region.cut.x - 1U); }

#endif
