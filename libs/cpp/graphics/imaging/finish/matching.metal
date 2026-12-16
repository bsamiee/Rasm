#include "graphics/effects/color_match.h"
#include "graphics/imaging/finish/matching.h"
#include "graphics/shading/sampling.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto lattice_node(const uint2 address, const uint side) -> uint3 { return uint3(address.x, address.y % side, address.y / side); }

static inline auto lattice_address(const uint3 node, const uint side) -> uint2 { return uint2(node.x, node.y + side * node.z); }

static inline auto lattice_sample(const metal::texture2d<float> table, const float3 color) -> float3 {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const uint side = table.get_width();
    const float3 position = metal::saturate(color) * float(side - 1U);
    const float z = metal::floor(position.z);
    const float2 xy = position.xy + 0.5F;
    const auto slice = [&](const float depth) { return table.sample(linear, xy + float2(0.0F, depth * float(side))).rgb; };
    return metal::mix(slice(z), slice(metal::min(z + 1.0F, float(side - 1U))), position.z - z);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void match_identity(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant metal_grid_origin& origin [[buffer(1)]], const uint2 within [[thread_position_in_grid]]) {
    const uint2 at = grid_position(within, origin);
    const uint side = output.get_width();
    output.write(float4(float3(lattice_node(at, side)) / float(side - 1U), 1.0F), at);
}

[[kernel]] void match_observations(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> source [[texture(1)]],
    metal::texture2d<float> reference [[texture(2)]],
    metal::texture2d<float> table [[texture(3)]],
    constant Match_observations& settings [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 at = grid_position(within, origin);
    const float2 uv = color_match::sample_point(at, texture_extent(output), settings.seed);
    const float3 axis = color_match::axis(settings.round, settings.seed);
    const float4 original = color_match::sampled(uv, source, [&](const float3 rgb) { return lattice_sample(table, rgb); });
    const float4 target = color_match::sampled(uv, reference, [](const float3 rgb) { return rgb; });
    const auto bin = [&](const float4 sample) { return float(color_match::bin_of(sample.rgb, axis, settings.bins)); };
    output.write(float4(bin(original), bin(target), float(color_match::weight(original.a)), float(color_match::weight(target.a))), at);
}

[[kernel]] void match_prefix(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> samples [[texture(1)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 at = grid_position(within, origin);
    const uint width = samples.get_width();
    const auto count = [&](const auto& self, const float2 total, const uint x) -> float2 {
        const float4 pair = samples.read(uint2(x, at.y));
        const float2 next = total + metal::select(float2(0.0F), pair.zw, pair.xy <= float(at.x));
        return x + 1U < width ? self(self, next, x + 1U) : next;
    };
    output.write(float4(count(count, float2(0.0F), 0U), 0.0F, 1.0F), at);
}

[[kernel]] void match_distribution(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> rows [[texture(1)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 at = grid_position(within, origin);
    const uint height = rows.get_height();
    const auto sum = [&](const auto& self, const float2 total, const uint y) -> float2 {
        const float2 next = total + rows.read(uint2(at.x, y)).xy;
        return y + 1U < height ? self(self, next, y + 1U) : next;
    };
    output.write(float4(sum(sum, float2(0.0F), 0U), 0.0F, 1.0F), at);
}

[[kernel]] void match_curve(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> cdf [[texture(1)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 at = grid_position(within, origin);
    const float correction = color_match::correction(at.x, cdf.get_width(), [&](const uint bin) { return cdf.read(uint2(bin, 0U)).xy; });
    output.write(float4(correction, 0.0F, 0.0F, 1.0F), at);
}

[[kernel]] void match_iteration(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> current [[texture(1)]],
    metal::texture2d<float> curve [[texture(2)]],
    constant Match_iteration& settings [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 at = grid_position(within, origin);
    output.write(float4(color_match::remapped(current.read(at).rgb, color_match::axis(settings.round, settings.seed), curve), 1.0F), at);
}

[[kernel]] void match_smooth(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> current [[texture(1)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 at = grid_position(within, origin);
    const uint side = output.get_width();
    const float3 color = color_match::smoothed(lattice_node(at, side), int(side) - 1, [&](const uint3 node) { return current.read(lattice_address(node, side)).rgb; });
    output.write(float4(color, 1.0F), at);
}

[[kernel]] void match_strength(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float> table [[texture(2)]],
    constant Match_strength& settings [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 at = grid_position(within, origin);
    output.write(color_match::applied(input.read(at), settings.strength, [&](const float3 rgb) { return lattice_sample(table, rgb); }), at);
}
