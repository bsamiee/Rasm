#include <metal_stdlib>

#include "graphics/effects/fields.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/vector/paths.h"
#include "graphics/vector/ribbons.h"
#include "ribbons.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool ribbon_deep [[function_constant(0)]];

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void effect_ribbons_step(device effect_ribbon_station* const history [[buffer(0)]],
    constant uint4& head [[buffer(1)]],
    constant effect_ribbon_flight& flight [[buffer(2)]],
    constant shading_scatter_settings& starts [[buffer(3)]],
    const device uchar* const fields [[buffer(4)]],
    constant float2& span [[buffer(5)]],
    const metal::texture3d<float> flow [[texture(0)]],
    const uint index [[thread_position_in_grid]]) {
    const uint length = flight.stations;
    const uint start = index * length;
    const uint last = head.x;
    const float3 low(flight.corner);
    const float3 size(flight.size);
    const float4 lasting = unit_draws(index, flight.seed);
    const float ending = metal::mix(flight.ending.x, flight.ending.y, lasting.x);
    const auto birth = [&](const uint phase, const float left) -> effect_ribbon_station {
        const Scatter elements(starts);
        const float2 sides = size.xy / metal::min(size.x, size.y);
        const float rank = unit_draws(index, flight.seed, phase).x;
        const int level = metal::min(int(-0.5F * metal::fast::log2(rank)), int(starts.levels) - 1);
        const Scatter_lattice lattice = elements.lattice(level);
        const float2 minimum = metal::ceil((-0.5F * sides - lattice.origin) / lattice.cell - 0.5F);
        const float2 maximum = metal::floor((0.5F * sides - lattice.origin) / lattice.cell - 0.5F);
        const uint2 cells = uint2(metal::max(1.0F, maximum - minimum + 1.0F));
        const ulong slots = ulong(cells.x) * ulong(cells.y);
        const ulong slot = ((ulong(index) * slots) / flight.count + branch(flight.seed, phase)) % slots;
        const int2 cell = int2(minimum) + int2(uint2(uint(slot % cells.x), uint(slot / cells.x)));
        const Scatter_element element = elements.element(lattice, cell, 0.0F, scatter_followed(fields, span, starts.time));
        const float2 share = element.site / sides + 0.5F;
        const float gain = metal::all(share >= 0.0F && share < 1.0F) ? element.gain * element.share : 0.0F;
        return {packed_float3(low + float3(share, element.draw.w) * size), -gain, safe_div(element.size, starts.size), 0.0F, left};
    };
    const auto first = [&] {
        const effect_ribbon_station placed = birth(0U, ending > 0.0F ? lasting.y : 1.0F);
        history[start + last] = placed;
        return placed;
    };
    const effect_ribbon_station before = head.y == 0U ? first() : history[start + last];
    const auto velocity = [&](const float3 place) {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        const auto read = [&] {
            const float3 held = flow.sample(linear, safe_div(place - low, size, float3(0.5F))).xyz;
            return metal::select(float3(0.0F), held, metal::isfinite(held)) * float3(1.0F, 1.0F, float(ribbon_deep));
        };
        return flight.speed * (metal::is_null_texture(flow) ? float3(effect_swirls(place.xy, flight.swirls, flight.seed), 0.0F) : read());
    };
    const float3 from(before.place);
    const float3 way = midway(from, flight.interval, velocity);
    const float3 next = from + way * flight.interval;
    const float3 relative = next - low;
    const float left = before.left - ending * flight.interval;
    const bool inside = metal::all(relative.xy >= 0.0F && relative.xy < size.xy) && (!ribbon_deep || (relative.z >= 0.0F && relative.z < size.z));
    const auto continued = [&]() -> effect_ribbon_station {
        const float3 tangent = safe_normalize(next - from);
        const float gain = metal::abs(before.gain);
        return {packed_float3(next), metal::any(tangent != 0.0F) ? gain : -gain, before.width, metal::length(way), left};
    };
    history[start + (last + 1U) % length] = inside && before.gain != 0.0F && left > 0.0F ? continued() : birth(head.z + 1U, 1.0F);
}

[[kernel, required_threads_per_threadgroup(effect_ribbon_lanes, 1U, 1U)]] void effect_ribbons_join(const device effect_ribbon_station* const history [[buffer(0)]],
    constant uint4& head [[buffer(1)]],
    constant effect_ribbon_look& stated [[buffer(2)]],
    const device field_knot* const knots [[buffer(3)]],
    device vector_joint* const joints [[buffer(4)]],
    device float* const distances [[buffer(5)]],
    device vector_ribbon_path* const paths [[buffer(6)]],
    device vector_ribbon* const ribbons [[buffer(7)]],
    const uint index [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]]) {
    const effect_ribbon_look look = stated;
    const uint length = look.stations;
    const uint first = index * length;
    const uint count = head.y;
    const auto sample = [&](const uint age) { return history[first + (head.x + length - age) % length]; };
    const auto position = [&](const effect_ribbon_station station, const uint age) {
        const float3 place(station.place);
        return age + 1U < count && station.gain > 0.0F ? metal::mix(float3(sample(age + 1U).place), place, look.share) : place;
    };
    const auto joint = [&](const uint age) {
        const effect_ribbon_station station = sample(age);
        const float share = float(age) / float(length - 1U);
        const float thin = 1.0F - look.taper * share;
        const float left = look.fading > 0.0F ? metal::powr(metal::saturate(station.left), look.fading) : 1.0F;
        const auto scaled = [&] { return Value_colors{look.speeds, shading_texture_table{}, {{knots, look.knots, 0U}, look.blend, field_measure_value}}.at(station.speed); };
        const float4 ink = metal::mix(float4(look.root), float4(look.tip), share) * (look.knots > 0U ? scaled() : float4(1.0F));
        const float4 color = ink * float4(float3(metal::abs(station.gain)), thin * thin * left);
        return vector_joint{packed_float3(position(station, age)), metal::copysign(station.width * thin, station.gain), packed_float4(color)};
    };
    constexpr uint lanes = effect_ribbon_lanes;
    fold(Steps<vector_curve_limit>(1U + metal::subsat(count, 1U) / lanes), 0.0F, [&](const uint block, const float before) {
        const uint age = block * lanes + lane;
        const vector_joint row = age < count ? joint(age) : vector_joint{};
        const auto segment = [&] {
            const effect_ribbon_station newer = sample(age - 1U);
            return newer.gain > 0.0F ? metal::distance(float3(row.position), position(newer, age - 1U)) : 0.0F;
        };
        const float distance = age > 0U && age < count ? segment() : 0.0F;
        const float along = before + metal::simd_prefix_inclusive_sum(distance);
        const auto store = [&] {
            joints[first + age] = row;
            distances[first + age] = along;
        };
        age < count ? store() : void();
        return before + metal::simd_sum(distance);
    });
    const auto store = [&] {
        paths[index] = {first, count, 0U};
        vector_ribbon line{};
        line.path = index;
        line.beneath = vector_none;
        line.beneath_paint = vector_none;
        constexpr uint pieces = vector_ribbon_group_limit * vector_ribbon_group_pieces;
        const uint runs = 1U + (length - 2U) / pieces;
        each(Steps<vector_curve_limit>(runs), [&](const uint run) {
            const uint start = run * pieces;
            const uint last = metal::min(start + pieces, metal::subsat(count, 1U));
            const bool drawn = last > start;
            vector_ribbon part = line;
            part.start = {drawn ? start : 1U, 0.0F, drawn ? joint(start).values : packed_float4(0.0F)};
            part.end = {drawn ? last - 1U : 0U, 1.0F, drawn ? joint(last).values : packed_float4(0.0F)};
            ribbons[index * runs + run] = part;
        });
    };
    lane == 0U ? store() : void();
}
