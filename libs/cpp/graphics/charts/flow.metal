#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "graphics/vector/chains.hxx"
#include "graphics/vector/paints.h"
#include "graphics/vector/paths.h"
#include "graphics/vector/ribbons.h"

#include "flow.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Drift {
    float2 texel;
    float3 vector;
    float along;
};

struct Streak {
    float2 at;
    float2 heading;
    float2 sum;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace graphics::charts {

static inline auto stored_direction(const float2 vector, const chart_flow flow) -> float4 {
#pragma METAL fp math_mode(safe)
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

[[kernel]] void chart_flow_noise(const metal::texture2d<float, metal::access::write> tile [[texture(0)]], const constant uint& seed [[buffer(0)]]) {
    const uint2 texel = grid_position();
    tile.write(float4(unit_draws(pcg(uint3(texel, seed))).x), texel);
}

[[kernel]] void chart_flow_field(const metal::texture2d<float, metal::access::write> field [[texture(0)]],
    const metal::texture2d<float, metal::access::read> vectors [[texture(1)]],
    const constant chart_flow& flow [[buffer(0)]]) {
    const uint2 texel = grid_position();
    field.write(graphics::charts::stored_direction(vectors.read(texel).xy, flow), texel);
}

[[kernel]] void chart_flow_streaks(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> field [[texture(1)]],
    const metal::texture2d<float> tile [[texture(2)]],
    const constant chart_flow& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const chart_flow flow = settings;
    const float2 size = float2(texture_extent(field));
    const auto texel = [&](const float2 at) { return float2(flow.corner) + at * float2(flow.step); };
    const auto read = [&](const float2 at) { return field.sample(unit_linear, texel(at) / size); };
    const float2 at = graphics::shading::sample_position(pixel);
    const float4 center = read(at);
    const float scale = metal::log2(flow.grain) + 0.5F * (metal::log2(metal::abs(flow.step.x)) + metal::log2(metal::abs(flow.step.y)));
    const float share = metal::smoothstep(0.0F, 1.0F, metal::fract(scale));
    const float pitch = metal::exp2(metal::floor(scale)) * float(chart_flow_tile);
    const auto noise = [&](const float2 place) {
        const float2 turned = texel(place) / pitch;
        const float2 levels(tile.sample(tile_linear, turned).r, share > 0.0F ? tile.sample(tile_linear, 0.5F * turned).r : 0.5F);
        return 0.5F + metal::dot(levels - 0.5F, float2(1.0F - share, share)) / metal::length(float2(1.0F - share, share));
    };
    const auto traced = [&](const float side) {
        const bool axes = flow.direction == chart_direction_axis;
        const float stride = flow.length / float(flow.steps);
        const auto advanced = [&](const uint index, const Streak held) {
            const float2 sampled = graphics::charts::drawn_direction(read(held.at + 0.5F * stride * held.heading).xy, flow);
            const float2 heading = sampled * (axes ? metal::copysign(1.0F, metal::dot(sampled, held.heading)) : side);
            const float2 next = held.at + stride * heading;
            const float place = float(index + 1U) / float(flow.steps + 1U);
            const float wave = metal::cospi(2.0F * (side * place - metal::fract(flow.phase)));
            const float weight = (0.5F + 0.5F * metal::cospi(place)) * metal::mix(1.0F, wave, flow.ripple);
            const float2 reached = texel(next);
            const bool inside = metal::all(reached > 0.0F && reached < size) && metal::any(heading != 0.0F);
            return inside ? Streak{next, heading, held.sum + weight * float2(noise(next), 1.0F)} : Streak{held.at, float2(0.0F), held.sum};
        };
        const Streak start{at, side * graphics::charts::drawn_direction(center.xy, flow), float2(0.0F)};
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

[[kernel]] void chart_flow_arrows(
    const metal::texture2d<float, metal::access::read> vectors [[texture(0)]], device chart_arrow* const arrows [[buffer(0)]], const constant chart_flow& settings [[buffer(1)]]) {
    const uint2 place = grid_position();
    const chart_flow flow = settings;
    const float2 step(flow.step);
    const float2 pitch(chart_flow_pitch(flow.spacing, step.x), chart_flow_pitch(flow.spacing, step.y));
    const float2 texel = (metal::floor(float2(flow.corner) / pitch) + metal::sign(step) * float2(place) + 0.5F) * pitch;
    const float4 mean = fold_footprint(Footprint(texel, metal::max(pitch, 1.0F)), texture_extent(vectors), float4(0.0F), [&](const uint2 at, const float share, const float4 sum) {
        return sum + share * graphics::charts::stored_direction(vectors.read(at).xy, flow);
    });
    const float2 heading = graphics::charts::drawn_direction(mean.xy, flow);
    const bool held = mean.w > 0.0F && metal::any(heading != 0.0F);
    arrows[place.y * flow.columns + place.x] = {
        packed_float2((texel - float2(flow.corner)) / step), held ? metal::precise::atan2(heading.x, -heading.y) : NAN, present(flow.reference * mean.z / mean.w, mean.w > 0.0F)
    };
}

[[kernel]] void chart_flow_trails(device vector_joint* const joints [[buffer(0)]],
    device float* const distances [[buffer(1)]],
    device vector_ribbon_path* const paths [[buffer(2)]],
    device vector_ribbon* const ribbons [[buffer(3)]],
    device vector_paint* const paints [[buffer(4)]],
    const metal::texture2d<float> field [[texture(0)]],
    const metal::texture2d<float> densities [[texture(1)]],
    const metal::texture2d<float> widths [[texture(2)]],
    const metal::texture2d<float> strengths [[texture(3)]],
    const device field_knot* const knots [[buffer(5)]],
    const constant chart_flow& settings [[buffer(6)]],
    const constant chart_trails& trails [[buffer(7)]]) {
#pragma METAL fp math_mode(safe)
    const uint2 place = grid_position();
    constexpr uint leading = 32U;
    constexpr float appearing = 0.15F;
    const chart_flow flow = settings;
    const float2 size = float2(texture_extent(field));
    const float2 step(flow.step);
    const float2 pitch(chart_flow_pitch(flow.spacing, step.x), chart_flow_pitch(flow.spacing, step.y));
    const float2 first = metal::floor(float2(flow.corner) / pitch);
    const uint2 offset = metal::select(uint2(0U) - place, place, step > 0.0F);
    const uint2 cell = as_type<uint2>(int2(first)) + offset;
    const uint own = pcg(uint3(cell, flow.seed)).x;
    const float4 lasting = unit_draws(own);
    const float life = metal::mix(trails.life.x, trails.life.y, lasting.x);
    const float epoch = life * 0x1p16F;
    const float time = coordinate_remainder(trails.time, epoch * 0x1p16F);
    const float within = coordinate_remainder(time, epoch);
    const float elapsed = coordinate_remainder(within, life);
    const uint epochs = uint(int(metal::rint((time - within) / epoch)));
    const uint completed = uint(int(metal::rint((within - elapsed) / life)));
    const float turns = elapsed / life + lasting.y;
    const uint cycle = (epochs << 16U) + completed + uint(int(metal::floor(turns)));
    const float age = life * metal::fract(turns);
    const float4 started = unit_draws(pcg(uint3(own, cycle, flow.seed)).x);
    const auto flown = [&](const float2 texel) {
        const float4 held = field.sample(unit_linear, texel / size);
        const bool covered = held.w > 0.0F && metal::all(texel >= 0.0F && texel <= size);
        return covered ? float3(graphics::charts::drawn_direction(held.xy, flow), flow.reference * held.z / held.w) : float3(0.0F);
    };
    const auto moved = [&](const Drift held, const float seconds) {
        const auto way = [&](const float3 vector) { return vector.xy * (vector.z * trails.pace) * step; };
        const float2 middle = held.texel + 0.5F * seconds * way(held.vector);
        const float2 texel = held.texel + seconds * way(flown(middle));
        return Drift{texel, flown(texel), held.along};
    };
    const float shown = metal::min(age, trails.tail);
    const float2 seed = (float2(as_type<int2>(cell)) + started.xy) * pitch;
    const auto varied = [&](const float number, const metal::texture2d<float> factors) { return metal::is_null_texture(factors) ? number : number * factors.sample(unit_linear, seed / size).r; };
    const Drift birth{seed, flown(seed), 0.0F};
    const Drift tail = fold(Steps<leading>(age > shown ? leading : 0U), birth, [&](const uint, const Drift held) { return moved(held, (age - shown) / float(leading)); });
    const float opened = varied(trails.thickness, widths) * metal::saturate(metal::min(age, life - age) / (appearing * life));
    const uint trail = place.y * flow.columns + place.x;
    const uint stations = metal::clamp(trails.stations, 2U, uint(chart_trail_most_stations));
    const auto paged = [&](const float2 texel) { return (texel - float2(flow.corner)) / step; };
    const Drift head = fold(Steps<chart_trail_most_stations>(stations), tail, [&](const uint station, const Drift held) {
        const float share = float(station) / float(stations - 1U);
        const Drift next = station == 0U ? held : moved(held, shown / float(stations - 1U));
        const float2 page = paged(next.texel);
        const float along = held.along + Path_length::distance(float3(page, 0.0F), float3(paged(held.texel), 0.0F));
        const uint index = trail * stations + station;
        joints[index] = {packed_float3(page, 0.0F), opened * metal::sqrt(share), packed_float4(next.texel, next.vector.z, (1.0F - share) * shown)};
        distances[index] = along;
        return Drift{next.texel, next.vector, along};
    });
    const float4 color = graphics::charts::channel_colors(trails.color, knots).at(head.vector.z);
    const float gain = varied(trails.strength, strengths) * metal::powr(1.0F - metal::fract(turns), trails.fading);
    const bool present = birth.vector.z > 0.0F && started.z < varied(trails.density, densities);
    paints[trail].tint = float4(display_encoded(color.rgb * metal::max(gain, 1.0F), trails.encoding), present ? color.a * metal::min(gain, 1.0F) : 0.0F);
    paths[trail] = {trail * stations, stations, 0U};
    ribbons[trail] = {trail, {0U, 0.0F, packed_float4(0.0F)}, {stations - 2U, 1.0F, packed_float4(0.0F)}, 0U, uint(vector_none), trail, uint(vector_none), trail + 1U, packed_float2(0.0F)};
}
