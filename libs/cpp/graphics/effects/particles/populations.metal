#include <metal_stdlib>

#include "graphics/shading/camera.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "populations.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Store>
[[gnu::always_inline]] static inline auto emitted(const population_emission emission, const uint3 cell, const Store store) -> uint {
    const Scatter_frame read{transform(emission.within)};
    const float across = 0.5F * emission.tile;
    const Population_view view{.at = float2(emission.origin) + (float2(cell.xy) + 0.5F) * emission.tile, .stratum = int(cell.z)};
    const auto owned = [&](const uint held, const Scattered element, const float2 offset, const Scatter_lattice lattice) {
        const bool inside = metal::all(-offset >= -across && -offset < across);
        return inside ? (store(held, element, lattice), held + 1U) : held;
    };
    const auto walked = [&] { return population_fold(emission.population, view, [&](const float, const float, const Scatter_lattice) { return M_SQRT2_F * across; }, read, read, 0U, owned); };
    return cell.z <= scatter_strata(emission.population.elements) ? walked() : 0U;
}

static inline auto thread_place(constant population_emission& emission, const uint3 cell) -> uint { return (cell.z * emission.tiles + cell.y) * emission.tiles + cell.x; }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void population_layer(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> colors [[texture(1)]], const device Population_layer& layer [[buffer(0)]]) {
    const uint2 position = grid_position();
    const population_sprite sprite = layer.sprite;
    const Sprite stamp{sprite, step_after(layer), pixel_length(sprite.frame)};
    const float2 at = transform(sprite.frame) * float3(shading::sample_position(position), 1.0F);
    const auto tint = [&](const float draw) { return ramp_sample(colors, 0U, sprite.colors, 0.0F, draw); };
    output.write(population_light<population_most_painted>(layer.population, stamp, at, Scatter_frame{transform(sprite.within)}, tint, colors.read(uint2(sprite.colors, 0U))), position);
}

[[kernel]] void population_count(device uint* const counts [[buffer(0)]], constant population_emission& emission [[buffer(1)]]) {
    const uint3 cell = grid_index();
    counts[thread_place(emission, cell)] = emitted(emission, cell, [](const uint, const Scattered, const Scatter_lattice) {});
}

[[kernel]] void population_emit(device population_element* const elements [[buffer(0)]],
    constant population_emission& emission [[buffer(1)]],
    constant population_draw& draw [[buffer(2)]],
    const device uint* const starts [[buffer(3)]]) {
    const uint3 cell = grid_index();
    const metal_scatter_parameters scatter = emission.population.elements;
    const Scatter_frame read{transform(emission.within)};
    const uint first = starts[thread_place(emission, cell)];
    emitted(emission, cell, [&](const uint rank, const Scattered element, const Scatter_lattice lattice) {
        each(Steps<1>(uint(first + rank < draw.capacity)),
            [&](const uint) { elements[first + rank] = stored(element, scatter_attitude(scatter, element, scatter_stream(scatter, read, element.site)), lattice); });
    });
}

[[kernel]] void population_part(device population_element* const elements [[buffer(0)]],
    constant population_emission& emission [[buffer(1)]],
    constant population_draw& draw [[buffer(2)]],
    const uint index [[thread_position_in_grid]]) {
    const auto crowded = [&] { return population_crowded(emission.population, scattered(elements[index]), emission.clearance, emission.contact, Scatter_frame{transform(emission.within)}); };
    each(Steps<1>(uint(index < metal::min(draw.count, draw.capacity) && crowded())), [&](const uint) { elements[index].share = 0.0F; });
}

[[kernel]] void population_drawn(device population_draw& draw [[buffer(0)]], const device uint& total [[buffer(1)]], constant uint& capacity [[buffer(2)]]) {
    draw = {total, capacity, {metal::hadd(metal::min(total, capacity), uint(population_batch - 1)) / uint(population_batch / 2), 1U, 1U}};
}

[[kernel]] void population_relax(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> sites [[texture(1)]], constant population_relaxation& relaxation [[buffer(0)]]) {
    const uint2 position = grid_position();
    constexpr int around = 2;
    constexpr uint span = 2U * uint(around) + 1U;
    const auto drawn = [&] {
        const float2 offset = unit_draws(int4(int2(position), 0, 0), relaxation.seed).xy - 0.5F;
        return float4(offset, even_rank(0.5F, int3(int2(position), 0), relaxation.seed, 1.0F), 1.0F);
    };
    const auto relaxed = [&] {
        const float4 held = sites.read(position);
        const float2 push = fold(Steps<span * span>(), float2(0.0F), [&](const uint index, const float2 sum) {
            const int2 step = int2(int(index % span), int(index / span)) - around;
            const float2 apart = held.xy - (float2(step) + texel(sites, int2(position) + step, metal_wrap_mode_code_periodic, metal_wrap_mode_code_periodic).xy);
            const float distance = metal::length(apart);
            const float near = metal::max(1.0F - distance / relaxation.reach, 0.0F);
            return metal::all(step == 0) || distance == 0.0F ? sum : sum + apart * (near * near / distance);
        });
        return float4(metal::clamp(held.xy + push * metal::min(relaxation.step / metal::max(metal::length(push), FLT_MIN), relaxation.step), -1.0F, 1.0F), held.zw);
    };
    output.write(relaxation.round == 0U ? drawn() : relaxed(), position);
}

INSTANTIATE("population_cull", object, element_cull, population_sprite);
INSTANTIATE("population_quads", mesh, element_quads, population_sprite);

[[fragment]] auto population_fragment(const Drawn_element drawn [[stage_in]],
    metal::texture2d<float, metal::access::read> colors [[texture(0)]],
    const device population_element* const elements [[buffer(0)]],
    constant population_sprite& sprite [[buffer(1)]],
    const device uchar* const outline [[buffer(2)]]) -> float4 {
    const population_element element = elements[drawn.index];
    const Sprite stamp{sprite, outline, pixel_length(sprite.frame)};
    const Scattered held = scattered(element);
    const bool shown = stamp.framed(held, stamp.reach(held.size, element.scale));
    const auto painted = [&] {
        const float4 fill = ramp_sample(colors, 0U, sprite.colors, 0.0F, held.draw.x);
        const Stamp placed{held, unpacked_turn(element.attitude), drawn.place - held.site - stamp.swayed(held.site), element.scale};
        return stamp.painted(float4(0.0F), placed, fill, colors.read(uint2(sprite.colors, 0U)));
    };
    return shown ? painted() : float4(0.0F);
}
