#include <metal_stdlib>

#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/imaging/filters/edges.h"
#include "graphics/imaging/filters/structure_tensor.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/sampling.h"
#include "graphics/shading/varying.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler linear_clamp(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
constexpr constant float line_profile = 0.7F;
constexpr constant float surround_ratio = 1.6F;
constexpr constant uint profile_taps = 5U;
constexpr constant uint trace_steps = 6U;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[stitchable]] auto edge_source_hue(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 {
    const float value = metal::max3(color.r, color.g, color.b);
    const float range = sat(color.rgb);
    const float2 sector = color.r >= value ? float2(color.g - color.b, 0.0F) : color.g >= value ? float2(color.b - color.r, 2.0F) : float2(color.r - color.g, 4.0F);
    const float phase = (safe_div(sector.x, range) + sector.y) / 3.0F;
    const float chroma = safe_div(range, metal::max(metal::abs(value), range));
    return float4(float2(metal::cospi(phase), metal::sinpi(phase)) * (chroma / math_tau), 0.0F, color.a);
}

[[stitchable]] auto edge_source_saturation(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 {
    const float value = metal::max3(color.r, color.g, color.b);
    const float range = sat(color.rgb);
    return float4(float3(safe_div(range, metal::max(metal::abs(value), range))), color.a);
}

[[stitchable]] auto edge_source_value(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(float3(metal::max3(color.r, color.g, color.b)), color.a); }

[[stitchable]] auto edge_source_alpha(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return color.aaaa; }

[[stitchable]] auto edge_source_luma(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(float3(metal::dot(float3(parameters_of<Edge_source_luma_parameters>(step).luminance), color.rgb)), color.a);
}

[[kernel]] void edge_fold(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> response [[texture(1)]],
    metal::texture2d<float, metal::access::read> total [[texture(2)]],
    constant Edge_fold& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(edge_folded(parameters.first != 0U ? float4(0.0F) : total.read(position), response.read(position), parameters.strongest), position);
}

[[kernel]] void edge_response(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> total [[texture(1)]],
    constant Edge_response_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(edge_resolved(total.read(position).rgb, parameters), position);
}

[[kernel]] void lines(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> labels [[texture(1)]],
    metal::texture2d<float, metal::access::read> strength [[texture(2)]],
    metal::texture2d<float, metal::access::read> line [[texture(3)]],
    metal::texture2d<float, metal::access::read> under [[texture(4)]],
    constant Lines_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const int2 seed = flood_sites(labels.read(position)).xy;
    const auto painted = [&] {
        const float2 uv = shading::sample_position(uint2(seed)) / float2(texture_extent(output));
        const auto narrowed = [&] {
            const float3 response = strength.read(uint2(seed)).rgb;
            return metal::mix(1.0F, metal::saturate(metal::max3(response.r, response.g, response.b)), parameters.width_by_strength);
        };
        const float width = varied(parameters.width, uv) * (parameters.width_by_strength > 0.0F ? narrowed() : 1.0F);
        const float2 offset = float2(int2(position) - seed);
        return stroke_coverage(offset, metal::length(offset), width);
    };
    const float coverage = seed.x >= 0 ? painted() : 0.0F;
    const float4 ink = line.read(uint2(0U)) * coverage;
    const float4 paper = under.read(metal::min(position, texture_extent(under) - 1U)) * parameters.floor;
    output.write(blend_normal_premul(paper, ink), position);
}

[[kernel]] void line_response(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> tensor [[texture(2)]],
    constant Coherent_lines& lines [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Orientation form = Orientation::of(tensor.read(position).xyz);
    const float2 center = shading::sample_position(position);
    const float spacing = 0.5F * lines.width;
    const float sigma = line_profile * lines.width;
    const auto weighted = [&](const float2 at, const float distance) {
        const float squared = distance * distance;
        const float2 weights = gaussian_weight(float2(squared, squared / (surround_ratio * surround_ratio)), sigma);
        return float4(weights * metal::saturate(straight_luma(source.sample(linear_clamp, at))), weights);
    };
    const float4 sum = fold(Steps<profile_taps>(), weighted(center, 0.0F), [&](const uint tap, const float4 held) {
        const float distance = float(tap + 1U) * spacing;
        const float2 across = distance * float2(-form.along.y, form.along.x);
        return held + weighted(center + across, distance) + weighted(center - across, distance);
    });
    output.write(float4(sum.y / sum.w - sum.x / sum.z, form.along, form.coherence), position);
}

[[kernel]] void coherent_lines(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float> response [[texture(2)]],
    constant Coherent_lines& lines [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 local = response.read(position);
    const float step = 0.5F * lines.width * lines.coherence * local.w;

    struct Walk {
        float2 at;
        float2 heading;
        float2 sum;
    };

    const auto traced = [&](const float2 heading) {
        const Walk start{shading::sample_position(position), heading, float2(0.0F)};
        return fold(Steps<trace_steps>(step > 0.0F ? trace_steps : 0U), start, [&](const uint index, const Walk held) {
            const float2 at = held.at + step * held.heading;
            const float4 found = response.sample(linear_clamp, at);
            const float2 turned = safe_normalize(metal::dot(found.yz, held.heading) < 0.0F ? -found.yz : found.yz);
            const float distance = float(index + 1U);
            return Walk{at, metal::any(turned != 0.0F) ? turned : held.heading, held.sum + gaussian_weight(distance * distance, 0.5F * float(trace_steps)) * float2(found.x, 1.0F)};
        }).sum;
    };
    const float2 mean = float2(local.x, 1.0F) + traced(local.yz) + traced(-local.yz);
    const float ink = metal::smoothstep(0.0F, 1.0F, (mean.x / mean.y - lines.threshold) / metal::max(lines.softness, FLT_MIN));
    output.write(metal::mix(float4(lines.paper), float4(lines.ink), ink) * source.read(position).a, position);
}
