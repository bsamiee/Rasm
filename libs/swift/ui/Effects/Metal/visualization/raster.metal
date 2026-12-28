#include <metal_stdlib>

#include "comparison.h"
#include "graphics/effects/visualization.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "visualization.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Streamline {
    float2 at;
    float2 heading;
    float2 sum;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto output_place(const uint2 pixel, const float2 extent) -> float2 { return shading::sample_position(pixel) / extent; }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [COMPARISON]

[[kernel]] void image_oklab(
    const metal::texture2d<float, metal::access::write> output [[texture(0)]], const metal::texture2d<float, metal::access::read> source [[texture(1)]], const uint2 gid [[thread_position_in_grid]]) {
    output.write(oklab_premultiplied(source.read(gid), shading_color_encoding{}), gid);
}

[[kernel]] void image_compare(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> first [[texture(1)]],
    const metal::texture2d<float> second [[texture(2)]],
    constant shader_image_comparison& record [[buffer(0)]],
    constant float4* const colors [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler lookup(metal::coord::normalized, metal::address::clamp_to_zero, metal::filter::linear);
    const Comparison comparison{record};
    const float2 extent = float2(texture_extent(output));
    const float2 at = output_place(gid, extent);
    const float2 other = comparison.aligned(at);
    const auto tapped = [&](const metal::texture2d<float> picture, const float2 center) {
        return [=, texel = 1.0F / float2(texture_extent(picture))](const float2 shift) { return picture.sample(lookup, center + shift * texel); };
    };
    const auto divided = [&] { return metal::mix(first.sample(lookup, at), second.sample(lookup, other), comparison.behind(at, 1.0F / extent)); };
    const auto compared = [&] { return premultiply(ramp_sample(colors, 0U, record.colors, 0.0F, comparison.level(tapped(first, at), tapped(second, other)))); };
    output.write(record.mode == shader_comparison_mode_split ? divided() : compared(), gid);
}

// --- [LINE_CONVOLUTION]

[[kernel]] void convolution_noise(const metal::texture2d<float, metal::access::write> tile [[texture(0)]], constant uint& seed [[buffer(0)]], const uint2 gid [[thread_position_in_grid]]) {
    tile.write(float4(unit_draws(pcg(uint3(gid, seed))).x), gid);
}

[[kernel]] void convolution_field(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> vectors [[texture(1)]],
    constant shader_convolution_field& record [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float2 vector = vectors.read(gid).xy;
    const float length = metal::length(vector);
    const float2 unit = safe_normalize(vector);
    const float2 heading = record.axes != 0U ? float2(unit.x * unit.x - unit.y * unit.y, 2.0F * unit.x * unit.y) : unit;
    const float weight = metal::min(length / (metal::abs(record.lowest) + record.span), 1.0F);
    output.write(metal::isfinite(length) ? float4(weight * heading, metal::saturate((length - record.lowest) / record.span), 1.0F) : float4(0.0F), gid);
}

[[kernel]] void line_convolution(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> field [[texture(1)]],
    const metal::texture2d<float> noise [[texture(2)]],
    constant shader_line_convolution& record [[buffer(0)]],
    constant float4* const colors [[buffer(1)]],
    constant float2* const weights [[buffer(2)]],
    const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    constexpr metal::sampler tiled(metal::coord::normalized, metal::address::repeat, metal::filter::linear);
    const float2 extent = float2(texture_extent(output));
    const float2 at = output_place(gid, extent);
    const bool axes = record.axes != 0U;
    const auto direction = [&](const float2 stored) {
        const auto halved = [&] {
            const float2 doubled = safe_normalize(stored);
            const float2 root = metal::sqrt(metal::max(0.5F + 0.5F * float2(doubled.x, -doubled.x), 0.0F));
            return metal::any(doubled != 0.0F) ? float2(root.x, metal::copysign(root.y, doubled.y)) : float2(0.0F);
        };
        return axes ? halved() : safe_normalize(stored);
    };
    const auto drawn = [&](const float2 place) { return noise.sample(tiled, place * record.grain + float2(record.drift, -record.drift)).r; };
    const float4 center = field.sample(smooth, at);
    const auto colored = [&] {
        const float2 stride = record.length / (extent * float(record.steps));
        const float2 own = direction(center.xy);
        const auto traced = [&](const uint side) {
            const float sense = side == 0U ? -1.0F : 1.0F;
            return fold(
                Steps<shader_most_convolution_steps>(record.steps),
                Streamline{at, sense * own, float2(0.0F)},
                [&](const uint index, const Streamline held) {
                    const float2 sampled = direction(field.sample(smooth, held.at + 0.5F * stride * held.heading).xy);
                    const float2 heading = sampled * (axes ? metal::copysign(1.0F, metal::dot(sampled, held.heading)) : sense);
                    const float2 next = held.at + stride * heading;
                    const float weight = weights[index][side];
                    const bool inside = metal::all(next > 0.0F && next < 1.0F) && metal::any(heading != 0.0F);
                    return inside ? Streamline{next, heading, held.sum + weight * float2(drawn(next), 1.0F)} : Streamline{held.at, float2(0.0F), held.sum};
                },
                [](const Streamline held) { return metal::any(held.heading != 0.0F); })
                .sum;
        };
        const float2 sum = float2(drawn(at), 1.0F) + (record.length > 0.0F ? traced(0U) + traced(1U) : float2(0.0F));
        const float streak = metal::saturate(0.5F + (sum.x / sum.y - 0.5F) * record.contrast * metal::sqrt(sum.y));
        const float4 color = ramp_sample(colors, 0U, record.colors, 0.0F, center.z / center.w);
        return premultiply(float4(color.rgb * metal::mix(1.0F - record.tint, 1.0F + record.tint, streak), color.a));
    };
    output.write(center.w > 0.0F ? colored() : float4(0.0F), gid);
}
