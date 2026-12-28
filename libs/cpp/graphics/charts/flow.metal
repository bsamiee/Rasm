#include <metal_stdlib>

#include "flow.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Streak {
    float2 at;
    float2 heading;
    float2 sum;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace charts {

static inline auto stored_direction(const float2 vector, const chart_flow flow) -> float4 {
    const float length = metal::length(vector);
    const float2 unit = safe_normalize(vector * float2(flow.axes));
    const float2 heading = flow.direction == chart_direction_axis ? float2(unit.x * unit.x - unit.y * unit.y, 2.0F * unit.x * unit.y) : unit;
    return metal::isfinite(length) ? float4(metal::min(length / flow.reference, 1.0F) * heading, length / flow.reference, 1.0F) : float4(0.0F);
}

static inline auto drawn_direction(const float2 stored, const chart_flow flow) -> float2 {
    const float2 unit = safe_normalize(stored);
    const float2 root = metal::sqrt(metal::max(0.5F + 0.5F * float2(unit.x, -unit.x), 0.0F));
    return flow.direction == chart_direction_axis && metal::any(unit != 0.0F) ? float2(root.x, metal::copysign(root.y, unit.y)) : unit;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void chart_flow_noise(const metal::texture2d<float, metal::access::write> tile [[texture(0)]], const constant uint& seed [[buffer(0)]], const uint2 texel [[thread_position_in_grid]]) {
    tile.write(float4(unit_draws(pcg(uint3(texel, seed))).x), texel);
}

[[kernel]] void chart_flow_field(const metal::texture2d<float, metal::access::write> field [[texture(0)]],
    const metal::texture2d<float, metal::access::read> vectors [[texture(1)]],
    const constant chart_flow& flow [[buffer(0)]],
    const uint2 texel [[thread_position_in_grid]]) {
    field.write(charts::stored_direction(vectors.read(texel).xy, flow), texel);
}

[[kernel]] void chart_flow_streaks(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> field [[texture(1)]],
    const metal::texture2d<float> tile [[texture(2)]],
    const constant chart_flow& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    constexpr metal::sampler repeating(metal::coord::normalized, metal::address::repeat, metal::filter::linear);
    const chart_flow flow = settings;
    const float2 size = float2(texture_extent(field));
    const auto texel = [&](const float2 at) { return float2(flow.corner) + at * float2(flow.step); };
    const auto read = [&](const float2 at) { return field.sample(smooth, texel(at) / size); };
    const float2 at = shading::sample_position(pixel);
    const float4 center = read(at);
    const float scale = metal::log2(flow.grain * metal::sqrt(metal::abs(flow.step[0] * flow.step[1])));
    const float share = metal::smoothstep(0.0F, 1.0F, metal::fract(scale));
    const float pitch = metal::exp2(metal::floor(scale)) * float(chart_flow_tile);
    const auto noise = [&](const float2 place) {
        const float2 turned = texel(place) / pitch;
        const float2 levels(tile.sample(repeating, turned).r, share > 0.0F ? tile.sample(repeating, 0.5F * turned).r : 0.5F);
        return 0.5F + metal::dot(levels - 0.5F, float2(1.0F - share, share)) / metal::length(float2(1.0F - share, share));
    };
    const auto traced = [&](const float side) {
        const bool axes = flow.direction == chart_direction_axis;
        const float stride = flow.length / float(flow.steps);
        const auto advanced = [&](const uint index, const Streak held) {
            const float2 sampled = charts::drawn_direction(read(held.at + 0.5F * stride * held.heading).xy, flow);
            const float2 heading = sampled * (axes ? metal::copysign(1.0F, metal::dot(sampled, held.heading)) : side);
            const float2 next = held.at + stride * heading;
            const float place = float(index + 1U) / float(flow.steps + 1U);
            const float wave = metal::cospi(2.0F * (side * place - metal::fract(flow.phase)));
            const float weight = (0.5F + 0.5F * metal::cospi(place)) * metal::mix(1.0F, wave, flow.ripple);
            const float2 reached = texel(next);
            const bool inside = metal::all(reached > 0.0F && reached < size) && metal::any(heading != 0.0F);
            return inside ? Streak{next, heading, held.sum + weight * float2(noise(next), 1.0F)} : Streak{held.at, float2(0.0F), held.sum};
        };
        const Streak start{at, side * charts::drawn_direction(center.xy, flow), float2(0.0F)};
        return fold(Steps<chart_flow_most_steps>(flow.steps), start, advanced, [](const Streak held) { return metal::any(held.heading != 0.0F); }).sum;
    };
    const auto drawn = [&] {
        const float2 sum = float2(noise(at), 1.0F) + (flow.length > 0.0F ? traced(-1.0F) + traced(1.0F) : float2(0.0F));
        const float streak = metal::saturate(0.5F + (sum.x / sum.y - 0.5F) * flow.contrast * metal::sqrt(metal::max(sum.y, 0.0F)));
        return float4(flow.reference * center.z / center.w, center.w, streak, 1.0F);
    };
    const bool covered = center.w > 0.0F && metal::all(texel(at) >= 0.0F && texel(at) <= size);
    output.write(covered ? drawn() : float4(0.0F), pixel);
}

[[kernel]] void chart_flow_arrows(const metal::texture2d<float, metal::access::read> vectors [[texture(0)]],
    device chart_arrow* const arrows [[buffer(0)]],
    const constant chart_flow& settings [[buffer(1)]],
    const uint2 place [[thread_position_in_grid]]) {
    const chart_flow flow = settings;
    const float2 step(flow.step);
    const float2 pitch(chart_flow_pitch(flow.spacing, step.x), chart_flow_pitch(flow.spacing, step.y));
    const float2 texel = (metal::floor(float2(flow.corner) / pitch) + metal::sign(step) * float2(place) + 0.5F) * pitch;
    const float4 mean = fold_footprint(Footprint(texel, metal::max(pitch, 1.0F)), texture_extent(vectors), float4(0.0F), [&](const uint2 at, const float share, const float4 sum) {
        return sum + share * charts::stored_direction(vectors.read(at).xy, flow);
    });
    const float2 heading = charts::drawn_direction(mean.xy, flow);
    const bool held = mean.w > 0.0F && metal::any(heading != 0.0F);
    arrows[place.y * flow.columns + place.x] = {packed_float2((texel - float2(flow.corner)) / step), held ? metal::precise::atan2(heading.x, -heading.y) : NAN, flow.reference * mean.z / mean.w};
}
