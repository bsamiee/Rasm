#include <metal_stdlib>

#include "graphics/effects/fields.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/viewport/view.h"
#include "ribbons.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool ribbon_deep [[function_constant(0)]];

// --- [TYPES] ---------------------------------------------------------------------------

struct Ribbon_edge {
    float4 position [[position]];
    float across;
    half4 color;
    float softness [[flat]];
};

struct Ribbon_section {
    float4 clip;
    float4 offset;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto ribbon_side(const float3 side, const float3 old_tangent, const float3 tangent) -> float3 {
    const float3 axis = metal::cross(old_tangent, tangent);
    const float cosine = metal::dot(old_tangent, tangent);
    const float3 turn = metal::cross(axis, side);
    const float3 carried = cosine > -0.9999F ? side + turn + metal::cross(axis, turn) / (1.0F + cosine) : side;
    const float3 projected = safe_normalize(carried - tangent * metal::dot(carried, tangent));
    return metal::any(projected != 0.0F) ? projected : ribbon_deep ? shading::orthogonal_tangent(tangent) : float3(-tangent.y, tangent.x, 0.0F);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void effect_ribbons_step(device effect_ribbon_station* const history [[buffer(0)]],
    constant uint4& head [[buffer(1)]],
    constant effect_ribbon_flight& flight [[buffer(2)]],
    constant metal_scatter_parameters& starts [[buffer(3)]],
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
    const auto birth = [&](const uint phase, const float left) __attribute__((always_inline)) -> effect_ribbon_station {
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
        return {packed_float3(low + float3(share, element.draw.w) * size), -gain, packed_float3(0.0F), safe_div(element.size, starts.size), 0.0F, left};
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
            const float3 held = flow.sample(linear, safe_div(place - low, size, 0.5F)).xyz;
            return metal::select(float3(0.0F), held, metal::isfinite(held)) * float3(1.0F, 1.0F, float(ribbon_deep));
        };
        return flight.speed * (metal::is_null_texture(flow) ? float3(effect_swirls(place.xy, flight.swirls, flight.seed), 0.0F) : read());
    };
    const float3 from(before.place);
    const float3 middle = from + velocity(from) * (0.5F * flight.interval);
    const float3 way = velocity(middle);
    const float3 next = from + way * flight.interval;
    const float3 relative = next - low;
    const float left = before.left - ending * flight.interval;
    const bool inside = metal::all(relative.xy >= 0.0F && relative.xy < size.xy) && (!ribbon_deep || (relative.z >= 0.0F && relative.z < size.z));
    const auto continued = [&]() -> effect_ribbon_station {
        const float3 tangent = safe_normalize(next - from);
        const auto prior = [&] { return float3(history[start + (last + length - 1U) % length].place); };
        const float3 old_tangent = head.y > 1U && before.gain > 0.0F ? safe_normalize(from - prior()) : float3(0.0F);
        const float gain = metal::abs(before.gain);
        return {packed_float3(next), metal::any(tangent != 0.0F) ? gain : -gain, packed_float3(ribbon_side(float3(before.side), old_tangent, tangent)), before.width, metal::length(way), left};
    };
    history[start + (last + 1U) % length] = inside && before.gain != 0.0F && left > 0.0F ? continued() : birth(head.z + 1U, 1.0F);
}

[[mesh, max_total_threads_per_threadgroup(effect_ribbon_lanes)]] void effect_ribbons_mesh(
    metal::mesh<Ribbon_edge, void, 2U * (effect_ribbon_segments + 1U), 2U * effect_ribbon_segments, metal::topology::triangle> strand,
    const device effect_ribbon_station* const history [[buffer(0)]],
    constant uint4& head [[buffer(1)]],
    constant uint3& layout_grid [[buffer(2)]],
    constant effect_ribbon_look& stated [[buffer(3)]],
    constant shading_camera_view& camera [[buffer(4), function_constant(ribbon_deep)]],
    const device field_knot* const knots [[buffer(5)]],
    const uint group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]]) {
    const effect_ribbon_look look = stated;
    const auto [length, pieces, first] = layout_grid;
    const uint piece = first + group;
    const uint valid = head.y;
    const uint age = (piece % pieces) * effect_ribbon_segments + lane - 1U;
    const bool followed = age + 1U < valid;
    const effect_ribbon_station station = age < valid ? history[(piece / pieces) * length + (head.x + length - age) % length] : effect_ribbon_station{};
    const float4 own(float3(station.place), station.gain);
    const float4 newer = metal::simd_shuffle_up(own, ushort(1U));
    const float4 older = metal::simd_shuffle_down(own, ushort(1U));
    const bool linked = followed && own.w > 0.0F;
    const float3 back = metal::select(own.xyz, older.xyz, linked);
    const float3 through = safe_normalize(metal::select(own.xyz, newer.xyz, newer.w > 0.0F) - back);
    const float3 tangent = metal::any(through != 0.0F) ? through : safe_normalize(own.xyz - back);
    const float3 place = metal::mix(back, own.xyz, look.share);
    const float2 extent(look.extent);
    const float2 ndc_per_pixel = float2(2.0F, -2.0F) / extent;
    const auto spatial = [&]() -> Ribbon_section {
        const viewport::View view = viewport::View::from(camera);
        const float3 ray = camera.depth.reciprocal != 0U ? safe_normalize(place - view.origin) : view.forward;
        const float3 facing = safe_normalize(metal::cross(ray, tangent));
        return {view.projection * float4(place, 1.0F), view.projection * float4(metal::any(facing != 0.0F) ? facing : ribbon_side(float3(station.side), tangent, tangent), 0.0F)};
    };
    const auto flat = [&]() -> Ribbon_section {
        return {float4(place.xy * look.scale * ndc_per_pixel + float2(-1.0F, 1.0F), 0.0F, 1.0F), float4(float2(-tangent.y, tangent.x) * look.scale * ndc_per_pixel, 0.0F, 0.0F)};
    };
    const Ribbon_section section = ribbon_deep ? spatial() : flat();
    const float2 heading = safe_normalize((section.offset.xy * section.clip.w - section.clip.xy * section.offset.w) / ndc_per_pixel);
    const float2 previous = metal::simd_shuffle_up(heading, ushort(1U));
    const bool turned = lane > 1U && metal::dot(heading, previous) < 0.0F;
    const float side = metal::simd_prefix_inclusive_product(metal::select(1.0F, -1.0F, turned));
    const float shade = 1.0F - float(age) / float(length - 1U);
    const float thin = 1.0F - look.taper * (1.0F - shade);
    const float left = look.fading > 0.0F ? metal::powr(metal::saturate(station.left), look.fading) : 1.0F;
    const auto scaled = [&] { return Value_colors{look.speeds, metal_table_texture{}, {{knots, look.knots, 0U}, look.blend, field_measure_value}}.at(station.speed); };
    const float4 along = metal::mix(float4(look.tip), float4(look.root), shade);
    const float4 ink = look.knots != 0U ? scaled() * along : along;
    const half4 color = half4(premultiply(float4(ink.rgb * metal::abs(own.w), ink.a), thin * thin * left));
    const float4 offset = look.in_box != 0U ? section.offset : float4(heading * ndc_per_pixel * section.clip.w, 0.0F, 0.0F);
    const float4 reach = look.width * station.width * thin * side * offset;
    const uint finite = uint(metal::all(metal::isfinite(section.clip)) && metal::all(metal::isfinite(reach)));
    const uint next_finite = metal::simd_shuffle_down(finite, ushort(1U));
    const uint corner = 2U * (lane - 1U);
    each(Steps<2U>(lane > 0U && lane <= effect_ribbon_segments + 1U ? 2U : 0U), [&](const uint edge) {
        const float outward = 2.0F * float(edge) - 1.0F;
        strand.set_vertex(corner + edge, Ribbon_edge{metal::fma(reach, float4(outward), section.clip), outward, color, look.softness});
    });
    const bool drawn = lane > 0U && lane <= effect_ribbon_segments && linked && (finite & next_finite) != 0U;
    const Ranked<uint> quads = simd_ranked(uint(drawn));
    each(Steps<6U>(drawn ? 6U : 0U), [&](const uint index) {
        constexpr metal::array<uint, 6> corners{0U, 1U, 2U, 2U, 1U, 3U};
        strand.set_index(6U * quads.before + index, uchar(corner + corners[index]));
    });
    each(Steps<1U>(uint(metal::simd_is_first())), [&](const uint) { strand.set_primitive_count(2U * quads.total); });
}

[[fragment]] auto effect_ribbons_ink(const Ribbon_edge in [[stage_in]]) -> half4 {
    const float distance = metal::abs(in.across);
    const float feather = metal::max(in.softness, metal::fwidth(distance));
    return in.color * half(1.0F - metal::smoothstep(1.0F - feather, 1.0F, distance));
}
