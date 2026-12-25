#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../../shading/sampling.h"
#ifdef __METAL_VERSION__
#include "../../shading/dual.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { relief_planes = 8, relief_side = 1 << 15, relief_slices = 64, relief_steps = 256 };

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
    constexpr float box = 1.0F / 12.0F;
    constexpr float spline = 4.0F * box;
    const float reach = texels(domain, radius);
    return metal::clamp(0.5F * metal::log2((0.25F * reach * reach + box) / (box + spline)), 0.0F, float(heights.get_num_mip_levels() - 1U));
}

// --- [SAMPLES]

template <metal::s_address Across, metal::t_address... Down>
static constexpr auto domain_row() -> metal::array<metal::sampler, 4> {
    return {{metal::sampler(metal::coord::normalized, Across, Down, metal::filter::linear, metal::mip_filter::linear)...}};
}

template <metal::s_address... Across>
static constexpr auto domain_table() -> metal::array<metal::array<metal::sampler, 4>, 4> {
    return {{domain_row<Across, metal::t_address::clamp_to_zero, metal::t_address::clamp_to_edge, metal::t_address::repeat, metal::t_address::mirrored_repeat>()...}};
}

constexpr constant auto domain_samplers = domain_table<metal::s_address::clamp_to_zero, metal::s_address::clamp_to_edge, metal::s_address::repeat, metal::s_address::mirrored_repeat>();

static_assert(metal_wrap_mode_code_black == 0U && metal_wrap_mode_code_clamp == 1U && metal_wrap_mode_code_periodic == 2U && metal_wrap_mode_code_mirror == 3U);

static inline auto domain_sample(const metal::texture2d<float, metal::access::sample> image, const Relief_domain domain, const float2 at, const float level) -> float4 {
    return image.sample(domain_samplers[domain.across & 3U][domain.down & 3U], at / float2(texture_extent(image)), metal::level(level));
}

static inline auto spline_basis(const float share) -> metal::float3x4 {
    const float2 t(share, 1.0F - share);
    const float2 inner = 4.0F + t * t * (3.0F * t - 6.0F);
    const float2 outer = t * t * t;
    const float2 slope = 0.5F * t * (4.0F - 3.0F * t);
    return metal::float3x4(float4(outer.y, inner, outer.x) / 6.0F, float4(-0.5F * t.y * t.y, -slope.x, slope.y, 0.5F * t.x * t.x), float4(t.y, 3.0F * t - 2.0F, t.x));
}

template <typename Texture>
static inline auto image_duals(const Texture image, const Relief_domain domain, const float2 at, const uint level = 0U) -> metal::array<Dual<2>, 4> {
    const uint2 extent = texture_extent(image, level);
    const float2 scale = float2(extent) / float2(texture_extent(image));
    const float2 grid = at * scale - 0.5F;
    const int2 base = int2(metal::floor(grid));
    const int4 columns = wrapped_index(domain.across, base.x + int4(-1, 0, 1, 2), int(extent.x));
    const int4 rows = wrapped_index(domain.down, base.y + int4(-1, 0, 1, 2), int(extent.y));
    const auto across = spline_basis(metal::fract(grid.x));
    const auto down = spline_basis(metal::fract(grid.y));
    const auto line = [&](const int y) {
        const auto read = [&](const int x) { return metal::min(x, y) >= 0 ? image.read(uint2(int2(x, y)), level) : float4(0.0F); };
        return metal::float4x4(read(columns.x), read(columns.y), read(columns.z), read(columns.w));
    };
    const metal::array<metal::float4x4, 4> taps{{line(rows.x), line(rows.y), line(rows.z), line(rows.w)}};
    const auto blended = [&](const int order_across, const int order_down) {
        const float4 weights = across[order_across];
        return metal::float4x4(taps[0] * weights, taps[1] * weights, taps[2] * weights, taps[3] * weights) * down[order_down];
    };
    const auto value = blended(0, 0);
    const auto first = metal::transpose(metal::float2x4(blended(1, 0) * scale.x, blended(0, 1) * scale.y));
    const auto second = metal::transpose(metal::float3x4(blended(2, 0) * (scale.x * scale.x), blended(1, 1) * (scale.x * scale.y), blended(0, 2) * (scale.y * scale.y)));
    const auto channel = [&](const int index) { return Dual<2>(value[index], first[index], metal::float2x2(second[index].xy, second[index].yz)); };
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
    const bool2 one_sided = wraps(domain, metal_wrap_mode_code_clamp) && (at == 0U || at == texture_extent(heights) - 1U);
    const float2 rise = central_difference([&](const float2 tap) { return texel(heights, int2(tap), domain.across, domain.down).r; }, float2(at), 1.0F);
    const float2 slope = safe_div(rise, metal::select(float2(2.0F), float2(1.0F), one_sided) * float2(domain.texel_size));
    return metal::select(float2(0.0F), slope, metal::isfinite(slope));
}

static inline auto slope_normal(const float2 slope) -> float3 { return metal::normalize(float3(-slope, 1.0F)); }

static inline auto normal_slope(const float3 normal) -> float2 {
    const float2 slope = safe_div(-normal.xy, float2(normal.z));
    return metal::select(float2(0.0F), slope, metal::isfinite(slope));
}

static inline auto raster_up(const float3 vector) -> float3 { return vector * float3(1.0F, -1.0F, 1.0F); }

#endif
