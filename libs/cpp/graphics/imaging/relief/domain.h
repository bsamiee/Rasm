#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/textures.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_relief_planes = 8, imaging_relief_side = 1U << 15U, imaging_relief_directions = 8U, imaging_relief_slices = 64, imaging_relief_steps = 256 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct imaging_relief_domain {
    packed_float2 texel_size PARAMETER(parameter_unit_meter, 0x1p-126F, __FLT_MAX__, "Width and height of a texel");
    shading_texture_wrap across MEANING("What lies past the left and right edges");
    shading_texture_wrap down MEANING("What lies past the top and bottom edges");
} imaging_relief_domain;

static_assert(sizeof(imaging_relief_domain) == 16U && alignof(imaging_relief_domain) == 4U);
static_assert(__builtin_offsetof(imaging_relief_domain, across) == 8U && __builtin_offsetof(imaging_relief_domain, down) == 12U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DOMAIN]

static inline auto wraps(const imaging_relief_domain domain, const shading_texture_wrap wrap) -> bool2 { return bool2(domain.across == wrap, domain.down == wrap); }

static inline auto texel_index(const imaging_relief_domain domain, const int2 at, const uint2 extent) -> int2 {
    return int2(wrapped_index(domain.across, at.x, int(extent.x)), wrapped_index(domain.down, at.y, int(extent.y)));
}

MEANING("The domain with the size a texel has on its own chart, as the charts of a mesh can differ in density. A picture has one size all over") static inline auto domain_at(
    const imaging_relief_domain domain, const metal::texture2d<float, metal::access::read> positions, const metal::texture2d<uint, metal::access::read> charts, const uint2 pixel)
    -> imaging_relief_domain {
    const Surface_location at = metal::is_null_texture(positions) ? Surface_location{} : surface_steps(positions, charts, pixel);
    const float2 found(metal::length(at.dx), metal::length(at.dy));
    return with<&imaging_relief_domain::texel_size>(domain, packed_float2(metal::select(float2(domain.texel_size), found, found > 0.0F)));
}

static inline auto span_level(const float span) -> float { return metal::max(0.0F, metal::log2(span)); }

// --- [SAMPLES]

static inline auto domain_sample(const metal::texture2d<float, metal::access::sample> image, const imaging_relief_domain domain, const float2 at, const float level) -> float4 {
    return trilinear(image, at, level, domain.across, domain.down);
}

template <typename Texture>
[[gnu::always_inline]] static inline auto image_duals(const Texture image, const imaging_relief_domain domain, const float2 at, const uint level = 0U) -> metal::array<Dual<2>, 4> {
    const Texture_level seen{image, level};
    const float2 scale = float2(texture_extent(seen)) / float2(texture_extent(image));
    const Texture_slopes found = texture_slopes(seen, at * scale, domain.across, domain.down);
    const auto first = metal::transpose(metal::float2x4(found.slope[0] * scale.x, found.slope[1] * scale.y));
    const auto second = metal::transpose(metal::float3x4(found.curvature[0] * (scale.x * scale.x), found.curvature[1] * (scale.x * scale.y), found.curvature[2] * (scale.y * scale.y)));
    const auto channel = [&](const int index) { return Dual<2>(found.value[index], first[index], metal::float2x2(second[index].xy, second[index].yz)); };
    return {{channel(0), channel(1), channel(2), channel(3)}};
}

static inline auto relief_dual(const metal::texture2d<float, metal::access::sample> heights, const imaging_relief_domain domain, const float2 at, const float radius) -> Dual<2> {
    const float squared = safe_div(radius * radius, domain.texel_size.x * domain.texel_size.y);
    const float level = metal::min(cubic_bspline_level(0.25F * squared), float(heights.get_num_mip_levels() - 1U));
    const uint below = uint(level);
    const float share = level - float(below);
    const auto fine = image_duals(heights, domain, at, below)[0];
    return share > 0.0F ? mix(fine, image_duals(heights, domain, at, below + 1U)[0], share) : fine;
}

// --- [SLOPES]

template <typename Texture>
static inline auto surface_slope(const Texture heights, const imaging_relief_domain domain, const uint2 at, const float center, const uint channel = 0U) -> float2 {
    const bool2 ends = wraps(domain, shading_texture_wrap_clamp);
    const auto height = [&](const int2 step) {
        const int2 near = int2(at) + step;
        const bool past = metal::any(ends && (near < 0 || near >= int2(texture_extent(heights))));
        return past ? NAN : texel(heights, near, domain.across, domain.down)[channel];
    };
    return safe_div(height_slope(center, height), float2(domain.texel_size));
}

static inline auto raster_up(const float3 vector) -> float3 { return vector * float3(1.0F, -1.0F, 1.0F); }

#endif
