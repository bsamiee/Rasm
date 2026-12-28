#include <metal_stdlib>

#include "damage.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/reduction.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto listed_marks(
    const Film_marked marked, const float2 middle, const float2 half_box, const Worker worker, threadgroup metal::atomic_uint& count, threadgroup Film_found (&found)[film_damage_limit_listed]) {
    constexpr uint budget = 0x10000U;
    static_cast<void>(worker.lane == 0U ? (metal::atomic_store_explicit(&count, 0U, metal::memory_order_relaxed), 0U) : 0U);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(Steps<film_damage_limit_populations>(marked.marking.marks), [&](const uint order) {
        const Nearby_marks held = marked.nearby(order, middle, half_box);
        each_share<budget>(held.count, worker, [&](const uint step) {
            const Film_candidate near = marked.candidate(held, step);
            const uint slot = near.kept ? metal::atomic_fetch_add_explicit(&count, 1U, metal::memory_order_relaxed) : film_damage_limit_listed;
            static_cast<void>(slot < film_damage_limit_listed ? (found[slot] = near.found, 0U) : 0U);
        });
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    return [marked, total = metal::atomic_load_explicit(&count, metal::memory_order_relaxed), &found](const float2 point, const Film_layers layers) {
        const auto summed = [&] {
            return fold(Steps<film_damage_limit_listed>(total), float4(0.0F), [&](const uint index, const float4 sum) { return sum + marked.wear(found[index], point, layers); });
        };
        return total <= film_damage_limit_listed ? summed() : marked.worn(point, layers);
    };
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_film_damage(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> film [[texture(1)]],
    metal::texture2d_array<float, metal::access::sample> drawings [[texture(2)]],
    metal::texture2d<float, metal::access::sample> guide [[texture(3)]],
    metal::texture2d<float, metal::access::read> table [[texture(4)]],
    const device Film_damage& record [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint2 within [[thread_position_in_threadgroup]],
    const uint2 group [[threads_per_threadgroup]]) {
    threadgroup metal::atomic_uint count;
    threadgroup Film_found found[film_damage_limit_listed];
    const uint2 at = grid_position();
    const Film_damage damage = record;
    const Film_marked marked{damage.marking, film_place_code_strip, Film_rows::after(&record + 1, damage.marking), {drawings, guide}};
    const float2 half_box = 0.5F * float2(group);
    const auto marks = listed_marks(marked, damage.marking.frame.gate(float2(at - within) + half_box), half_box * damage.marking.frame.pixel, {lane, group.x * group.y}, count, found);
    const float2 place = shading::sample_position(at);
    const float4 held = film.read(at);
    output.write(damage.stock == film_stock_code_none ? damaged(held, place, damage, Film_table{table}.depths(damage.marking.frame.stage), marks) : damaged_picture(held, place, damage, marks), at);
}

[[kernel]] void imaging_film_gate(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> picture [[texture(1)]],
    metal::texture2d_array<float, metal::access::sample> drawings [[texture(2)]],
    metal::texture2d<float, metal::access::sample> guide [[texture(3)]],
    const device Film_gate& record [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint2 within [[thread_position_in_threadgroup]],
    const uint2 group [[threads_per_threadgroup]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);
    threadgroup metal::atomic_uint count;
    threadgroup Film_found found[film_damage_limit_listed];
    const uint2 at = grid_position();
    const Film_gate gate = record;
    const Film_marked marked{gate.marking, film_place_code_gate, Film_rows::after(&record + 1, gate.marking), {drawings, guide}};
    const float2 half_box = 0.5F * float2(group);
    const auto marks = listed_marks(marked, gate.marking.frame.gate(float2(at - within) + half_box), half_box * gate.marking.frame.pixel, {lane, group.x * group.y}, count, found);
    const auto light = [&](const float2 place) { return picture.sample(linear, place); };
    output.write(projected(light, shading::sample_position(at), gate, marks, 1.0F, [](const float4 passed, const float2, const float) { return passed; }), at);
}
