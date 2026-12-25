#include <metal_stdlib>

#include "graphics/effects/particles/populations.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"
#include "graphics/shading/scatter.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void population_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> colors [[texture(1)]],
    const device Population_layer& layer [[buffer(0)]]) {
    const uint2 position = grid_position();
    const metal_population_parameters population = layer.population;
    const population_sprite sprite = layer.sprite;
    const device uchar* const outline = step_after(layer);
    const Sprite drawn{sprite, outline, pixel_length(sprite.frame)};
    const Scatter_frame read{transform(sprite.within)};
    const float2 at = transform(sprite.frame) * float3(shading::sample_position(position), 1.0F);
    const metal_scatter_parameters elements = population.elements;
    const auto reach = [&](const float size, const float, const Scatter_lattice) { return drawn.reach(size); };
    const auto tint = [&](const float draw) { return ramp_sample(colors, 0U, sprite.colors, 0.0F, draw); };
    const auto painted = [&](const float4 held, const Scattered element, const float2 offset, const Scatter_lattice) {
        const auto stamped = [&] {
            const float4 attitude = scatter_attitude(elements, element, scatter_stream(elements, read, element.site));
            return blend_normal_premul(held, drawn.painted(element, tint(element.draw.x), drawn.covered(element, attitude, offset)));
        };
        return metal::length(offset) < drawn.reach(element.size) ? stamped() : held;
    };
    const auto averaged = [&](const float4 held, const float count, const Scatter_lattice lattice) {
        const float2 values = scatter_values(elements, read, at);
        const float2 moments = scatter_moments(elements, lattice) * float2(values.x * values.x, values.y);
        const float4 color = scatter_tint(elements, lattice, [&](const float draw) { return premultiply(tint(draw)); });
        const float cover = 1.0F - metal::exp(-M_PI_F * drawn.filled(elements) * count * moments.x);
        return blend_normal_premul(held, cover * float4(color.rgb * moments.y, color.a * (1.0F - sprite.additivity)));
    };
    const Population_view view{at, drawn.pixel * drawn.pixel, sprite.crowding};
    output.write(population_fold(population, view, reach, read, float4(0.0F), painted, averaged), position);
}

[[kernel]] void population_emit(device population_element* const elements [[buffer(0)]],
    device population_draw& draw [[buffer(1)]],
    constant population_emission& emission [[buffer(2)]],
    const uint code [[thread_position_in_grid]]) {
    const metal_population_parameters population = emission.population;
    const metal_scatter_parameters scatter = population.elements;
    const Scatter_frame read{transform(emission.within)};
    const uint2 tile = uint2(metal::deinterleave(code));
    const float across = 0.5F * emission.tile;
    const float2 center = float2(emission.origin) + (float2(tile) + 0.5F) * emission.tile;
    device metal::atomic_uint& found = reinterpret_cast<device metal::atomic_uint&>(draw.count);
    device metal::atomic_uint& groups = reinterpret_cast<device metal::atomic_uint&>(draw.groups[0]);
    const auto store = [&](const population_element element) {
        const uint slot = metal::atomic_fetch_add_explicit(&found, 1U, metal::memory_order_relaxed);
        return each(Steps<1>(uint(slot < draw.capacity)), [&](const uint) {
            elements[slot] = element;
            metal::atomic_fetch_max_explicit(&groups, slot / uint(population_batch) + 1U, metal::memory_order_relaxed);
        });
    };
    const auto emitted = [&](const uint held, const Scattered element, const float2 offset, const Scatter_lattice lattice) {
        const bool owned = metal::all(-offset >= -across && -offset < across);
        const auto stored = [&] {
            const float4 attitude = scatter_attitude(scatter, element, scatter_stream(scatter, read, element.site));
            return held + store({element.draw, attitude, element.site, element.size, element.gain, element.magnitude, element.share, element.age, lattice.depth, lattice.scale, element.key});
        };
        return owned && !population_crowded(population, element, emission.clearance, emission.contact, read) ? stored() : held;
    };
    const auto walked = [&] { return population_fold(population, Population_view{center}, [&](const float, const float, const Scatter_lattice) { return M_SQRT2_F * across; }, read, 0U, emitted); };
    metal::all(tile < emission.tiles) ? walked() : 0U;
}

[[kernel]] void population_relax(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> sites [[texture(1)]],
    constant population_relaxation& relaxation [[buffer(0)]]) {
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

INSTANTIATE_STAGE("population_cull", object, element_cull, population_sprite);
INSTANTIATE_STAGE("population_quads", mesh, element_quads, population_sprite);

[[fragment]] auto population_fragment(const Drawn_element drawn [[stage_in]],
    metal::texture2d<float, metal::access::read> colors [[texture(0)]],
    const device population_element* const elements [[buffer(0)]],
    constant population_sprite& sprite [[buffer(1)]],
    const device uchar* const outline [[buffer(2)]]) -> float4 {
    const population_element element = elements[drawn.index];
    const Sprite stamp{sprite, outline, pixel_length(sprite.frame)};
    const Scattered held = scattered(element);
    return stamp.painted(held, ramp_sample(colors, 0U, sprite.colors, 0.0F, held.draw.x), stamp.covered(held, float4(element.attitude), drawn.place - held.site));
}
