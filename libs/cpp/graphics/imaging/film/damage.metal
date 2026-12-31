#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/textures.h"

#include "damage.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool gate_marked_stated [[function_constant(imaging_film_gate_constant_marked)]];
constant bool gate_drawn_stated [[function_constant(imaging_film_gate_constant_drawn)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto listed_marks(const Film_marked& marked,
    const float2 middle,
    const float2 half_box,
    const Worker worker,
    threadgroup metal::atomic_uint& count,
    threadgroup Film_found (&found)[imaging_film_damage_limit_listed]) {
    constexpr uint budget = 0x10000U;
    worker.lane == 0U ? metal::atomic_store_explicit(&count, 0U, metal::memory_order_relaxed) : void();
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(Steps<imaging_film_damage_limit_populations>(marked.marking.marks), [&](const uint order) {
        const Nearby_marks held = marked.nearby(order, middle, half_box);
        each_share<budget>(held.count, worker, [&](const uint step) {
            const Film_candidate near = marked.candidate(held, step);
            const uint slot = near.kept ? metal::atomic_fetch_add_explicit(&count, 1U, metal::memory_order_relaxed) : imaging_film_damage_limit_listed;
            slot < imaging_film_damage_limit_listed ? void(found[slot] = near.found) : void();
        });
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    return [&marked, middle, half_box, total = metal::atomic_load_explicit(&count, metal::memory_order_relaxed), &found](const float2 point, const auto asked) {
        const bool listed = total <= imaging_film_damage_limit_listed && metal::all(metal::abs(point - middle) <= half_box);
        const auto summed = [&] {
            return fold(Steps<imaging_film_damage_limit_listed>(total), float4(0.0F), [&](const uint index, const float4 sum) { return sum + marked.wear(found[index], point, asked); });
        };
        return listed ? summed() : marked.worn(point, asked);
    };
}

static inline auto rolled(const imaging_film_damage& damage) -> float { return wound(damage.contact); }

static inline auto rolled(const imaging_film_gate&) -> float { return 0.0F; }

static inline auto kept_grain(const metal::texture2d<float, metal::access::sample> film, const float2 place) -> float4 {
    constexpr uint side = 4U;
    const float4 sharp = sampled(film, place, Texture_filter{shading_texture_filter_lanczos, imaging_film_gate_lobes, shading_texture_wrap_clamp, shading_texture_wrap_clamp});
    const float2 first = metal::floor(place - 0.5F) - 0.5F;
    const metal::float2x4 around = fold(Steps<side * side>(), metal::float2x4(float4(INFINITY), float4(-INFINITY)), [&](const uint index, const metal::float2x4 held) {
        const float4 near = film.sample(edge_texels, first + float2(uint2(index % side, index / side)));
        return metal::float2x4(metal::min(held[0], near), metal::max(held[1], near));
    });
    return metal::clamp(sharp, around[0], around[1]);
}

template <typename Source, typename Marks>
[[gnu::always_inline]] static inline auto drawn_film(const imaging_film_damage& damage, const float2 at, const Source film, const Film_rows rows, const thread Marks& marks) -> float4 {
    const float2 shift = rows.shift(damage.marking.frame, damage.marking.marks, at);
    const float4 held = metal::any(shift != 0.0F) ? kept_grain(film, at - shift) : film.read(uint2(at));
    return damage.pictured != 0U ? damaged_picture(held, at, damage, marks) : damaged(held, at, damage, marks);
}

template <typename Source, typename Marks>
[[gnu::always_inline]] static inline auto drawn_film(const thread imaging_film_gate& gate, const float2 at, const Source picture, const Film_rows, const thread Marks& marks) -> float4 {
    const bool gate_drawn = is_function_constant_defined(gate_drawn_stated) && gate_drawn_stated;
    return projected([&](const float2 place, const bool softened) { return gate_drawn && !softened ? kept_grain(picture, place) : picture.sample(edge_linear, place); },
        at,
        gate,
        marks,
        1.0F,
        [](const auto& light, const float2, const float) { return light(float2(0.0F)); });
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <typename Record, imaging_film_place Place>
[[kernel]] void marked_film(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> film [[texture(1)]],
    metal::texture2d_array<float, metal::access::sample> drawings [[texture(2)]],
    metal::texture2d<float, metal::access::sample> guide [[texture(3)]],
    const device Record* const settings [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint2 within [[thread_position_in_threadgroup]],
    const uint2 group [[threads_per_threadgroup]]) {
    threadgroup metal::atomic_uint count;
    threadgroup Film_found found[imaging_film_damage_limit_listed];
    const uint2 at = grid_position();
    const Record record = *settings;
    const imaging_film_frame frame = record.marking.frame;
    const Film_marked marked{record.marking, Place, Film_rows::after(settings + 1, record.marking), {drawings, guide}, rolled(record)};
    const float2 half_box = 0.5F * float2(group);
    const float2 middle = float2(at - within) + half_box;
    const auto drawn = [&](const auto& marks) { return drawn_film(record, graphics::shading::sample_position(at), film, marked.rows, marks); };
    const auto worn = [&] {
        const float2 center = Place == imaging_film_place_gate ? frame.passing(middle) : frame.point(middle);
        return drawn(listed_marks(marked, center, half_box * frame.pixel, {lane, group.x * group.y}, count, found));
    };
    const bool clean = Place == imaging_film_place_gate && is_function_constant_defined(gate_marked_stated) ? !gate_marked_stated : record.marking.marks == 0U;
    output.write(clean ? drawn([](const float2, const auto) { return float4(0.0F); }) : worn(), at);
}

INSTANTIATE("imaging_film_damage", kernel, marked_film, imaging_film_damage, imaging_film_place_strip);
INSTANTIATE("imaging_film_gate", kernel, marked_film, imaging_film_gate, imaging_film_place_gate);
