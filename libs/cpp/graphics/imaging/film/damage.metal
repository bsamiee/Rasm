#include <metal_stdlib>

#include "damage.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/textures.h"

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
    return [marked, middle, half_box, total = metal::atomic_load_explicit(&count, metal::memory_order_relaxed), &found](const float2 point, const Film_layers layers) {
        const bool listed = total <= film_damage_limit_listed && metal::all(metal::abs(point - middle) <= half_box);
        const auto summed = [&] {
            return fold(Steps<film_damage_limit_listed>(total), float4(0.0F), [&](const uint index, const float4 sum) { return sum + marked.wear(found[index], point, layers); });
        };
        return listed ? summed() : marked.worn(point, layers);
    };
}

template <typename Source, typename Marks>
[[gnu::always_inline]] static inline auto drawn_film(const Film_damage damage, const float2 at, const Source film, const thread Marks& marks) -> float4 {
    const float4 held = film.read(uint2(at));
    return damage.pictured != 0U ? damaged_picture(held, at, damage, marks) : damaged(held, at, damage, marks);
}

template <typename Source, typename Marks>
[[gnu::always_inline]] static inline auto drawn_film(const Film_gate gate, const float2 at, const Source picture, const thread Marks& marks) -> float4 {
    return projected([&](const float2 place) { return picture.sample(edge_linear, place); }, at, gate, marks, 1.0F, [](const float4 passed, const float2, const float) { return passed; });
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <typename Record, film_place_code Place>
[[kernel]] void marked_film(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> film [[texture(1)]],
    metal::texture2d_array<float, metal::access::sample> drawings [[texture(2)]],
    metal::texture2d<float, metal::access::sample> guide [[texture(3)]],
    const device Record& settings [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint2 within [[thread_position_in_threadgroup]],
    const uint2 group [[threads_per_threadgroup]]) {
    threadgroup metal::atomic_uint count;
    threadgroup Film_found found[film_damage_limit_listed];
    const uint2 at = grid_position();
    const Record record = settings;
    const Film_frame frame = record.marking.frame;
    const Film_marked marked{record.marking, Place, Film_rows::after(&settings + 1, record.marking), {drawings, guide}};
    const float2 half_box = 0.5F * float2(group);
    const float2 middle = float2(at - within) + half_box;
    const auto marks = listed_marks(marked, Place == film_place_code_gate ? frame.passing(middle) : frame.point(middle), half_box * frame.pixel, {lane, group.x * group.y}, count, found);
    output.write(drawn_film(record, shading::sample_position(at), film, marks), at);
}

INSTANTIATE("imaging_film_damage", kernel, marked_film, Film_damage, film_place_code_strip);
INSTANTIATE("imaging_film_gate", kernel, marked_film, Film_gate, film_place_code_gate);
