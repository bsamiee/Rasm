#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { relief_planes = 8, relief_side = 1U << 15U, relief_directions = 8U, relief_slices = 64, relief_steps = 256 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Relief_domain {
    packed_float2 texel_size MEANING("Width and height of a texel in meters");
    metal_wrap_mode_code across MEANING("What lies past the left and right edges");
    metal_wrap_mode_code down MEANING("What lies past the top and bottom edges");
} Relief_domain;

static_assert(sizeof(Relief_domain) == 16U && alignof(Relief_domain) == 4U);
static_assert(__builtin_offsetof(Relief_domain, across) == 8U && __builtin_offsetof(Relief_domain, down) == 12U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DOMAIN]

static inline auto wraps(const Relief_domain domain, const metal_wrap_mode_code wrap) -> bool2 { return bool2(domain.across == wrap, domain.down == wrap); }

static inline auto texels(const Relief_domain domain, const float meters) -> float { return safe_div(meters, metal::sqrt(domain.texel_size.x * domain.texel_size.y)); }

static inline auto texel_index(const Relief_domain domain, const int2 at, const uint2 extent) -> int2 {
    return int2(wrapped_index(domain.across, at.x, int(extent.x)), wrapped_index(domain.down, at.y, int(extent.y)));
}

static inline auto span_level(const float span) -> float { return metal::max(0.0F, metal::log2(span)); }

static inline auto disc_level(const metal::texture2d<float, metal::access::sample> heights, const Relief_domain domain, const float radius) -> float {
    const float reach = texels(domain, radius);
    return metal::min(cubic_bspline_level(0.25F * reach * reach), float(heights.get_num_mip_levels() - 1U));
}

// --- [SAMPLES]

static inline auto domain_sample(const metal::texture2d<float, metal::access::sample> image, const Relief_domain domain, const float2 at, const float level) -> float4 {
    return trilinear(image, at, level, domain.across, domain.down);
}

template <typename Texture>
[[gnu::always_inline]] static inline auto image_duals(const Texture image, const Relief_domain domain, const float2 at, const uint level = 0U) -> metal::array<Dual<2>, 4> {
    const Texture_level seen{image, level};
    const float2 scale = float2(texture_extent(seen)) / float2(texture_extent(image));
    const Texture_slopes found = texture_slopes(seen, at * scale, domain.across, domain.down);
    const auto first = metal::transpose(metal::float2x4(found.slope[0] * scale.x, found.slope[1] * scale.y));
    const auto second = metal::transpose(metal::float3x4(found.curvature[0] * (scale.x * scale.x), found.curvature[1] * (scale.x * scale.y), found.curvature[2] * (scale.y * scale.y)));
    const auto channel = [&](const int index) { return Dual<2>(found.value[index], first[index], metal::float2x2(second[index].xy, second[index].yz)); };
    return {{channel(0), channel(1), channel(2), channel(3)}};
}

static inline auto relief_dual(const metal::texture2d<float, metal::access::sample> heights, const Relief_domain domain, const float2 at, const float radius) -> Dual<2> {
    const float level = disc_level(heights, domain, radius);
    const uint below = uint(level);
    const float share = level - float(below);
    const auto fine = image_duals(heights, domain, at, below)[0];
    return share > 0.0F ? mix(fine, image_duals(heights, domain, at, below + 1U)[0], share) : fine;
}

// --- [SLOPES]

static inline auto relief_slope(const metal::texture2d<float, metal::access::sample> heights, const Relief_domain domain, const float2 at, const float radius) -> float2 {
    const float level = disc_level(heights, domain, radius);
    const float pitch = metal::fast::exp2(level);
    return safe_div(central_difference([&](const float2 tap) { return domain_sample(heights, domain, tap, level).r; }, at, pitch), 2.0F * pitch * float2(domain.texel_size));
}

template <typename Texture>
static inline auto surface_slope(const Texture heights, const Relief_domain domain, const uint2 at) -> float2 {
    const bool2 ends = wraps(domain, metal_wrap_mode_code_clamp);
    const auto height = [&](const int2 step) {
        const int2 near = int2(at) + step;
        const bool past = metal::any(ends && (near < 0 || near >= int2(texture_extent(heights))));
        return past ? NAN : texel(heights, near, domain.across, domain.down).r;
    };
    return safe_div(height_slope(height), float2(domain.texel_size));
}

static inline auto raster_up(const float3 vector) -> float3 { return vector * float3(1.0F, -1.0F, 1.0F); }

#endif
