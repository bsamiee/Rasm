#include <metal_stdlib>

#include "graphics/shading/camera.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"
#include "populations.h"
#include "sprites.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Population_fields {
    Field_textures textures;
    metal::float3x2 within;

    auto extent() const -> float2 { return textures.extent(); }

    auto picture(const uint slot) const -> Texture_picture { return textures.picture(slot); }

    auto placed(const Field_site at, const field_basis basis) const -> Field_site {
        const auto shown = [&] {
            const metal::float3x3 share(float3(within[0], 0.0F), float3(within[1], 0.0F), float3(0.0F, 0.0F, 1.0F));
            const Field_site turned(share * at.location(), at.time, at.shutter);
            return with<&Field_site::point>(turned, turned.point + float3(within[2], 0.0F));
        };
        return basis == field_basis_frame ? shown() : at;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto followed(const device uchar* const fields, const population_emission emission, const uint first) {
    const Population_fields host{Field_textures::behind(fields, float2(1.0F)), transform(emission.within)};
    const Field_site origin(Surface_location{float3(0.0F), float3(0.0F), float3(0.0F)}, emission.population.elements.time);
    return Scatter_fields{static_cast<const device void*>(fields), shared_fields(fields_form), host, origin, metal::float2x3(float3(1.0F, 0.0F, 0.0F), float3(0.0F, 1.0F, 0.0F)), first};
}

[[gnu::always_inline]] static inline auto followed_elements(const device uchar* const fields, const population_emission emission) {
    return followed(fields, emission, __builtin_offsetof(metal_population_parameters, elements));
}

[[gnu::always_inline]] static inline auto followed_clusters(const device uchar* const fields, const population_emission emission) {
    return followed(fields, emission, __builtin_offsetof(metal_population_parameters, clusters));
}

template <typename Store>
[[gnu::always_inline]] static inline auto emitted(const population_emission emission, const device uchar* const fields, const uint3 cell, const Store store) -> uint {
    const float across = 0.5F * emission.tile;
    const Population_view view{.at = float2(emission.origin) + (float2(cell.xy) + 0.5F) * emission.tile, .stratum = int(cell.z)};
    const auto owned = [&](const uint held, const Scattered element, const float2 offset, const Scatter_lattice lattice) {
        const bool inside = metal::all(-offset >= -across && -offset < across);
        return inside ? (store(held, element, lattice), held + 1U) : held;
    };
    const auto walked = [&] {
        const auto reach = [&](const float, const float, const Scatter_lattice) { return M_SQRT2_F * across; };
        return population_fold(emission.population, view, reach, followed_elements(fields, emission), followed_clusters(fields, emission), 0U, owned);
    };
    return cell.z <= scatter_strata(emission.population.elements) ? walked() : 0U;
}

static inline auto thread_place(constant population_emission& emission, const uint3 cell) -> uint { return (cell.z * emission.tiles + cell.y) * emission.tiles + cell.x; }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_EFFECT(effect_population_layer);

[[kernel]] void population_count(device uint* const counts [[buffer(0)]], constant population_emission& emission [[buffer(1)]], const device uchar* const fields [[buffer(2)]]) {
    const uint3 cell = grid_index();
    counts[thread_place(emission, cell)] = emitted(emission, fields, cell, [](const uint, const Scattered, const Scatter_lattice) {});
}

[[kernel]] void population_emit(device population_element* const elements [[buffer(0)]],
    constant population_emission& emission [[buffer(1)]],
    constant population_draw& draw [[buffer(2)]],
    const device uint* const starts [[buffer(3)]],
    const device uchar* const fields [[buffer(4)]]) {
    const uint3 cell = grid_index();
    const metal_scatter_parameters scatter = emission.population.elements;
    const auto read = followed_elements(fields, emission);
    const uint first = starts[thread_place(emission, cell)];
    emitted(emission, fields, cell, [&](const uint rank, const Scattered element, const Scatter_lattice lattice) {
        each(Steps<1>(uint(first + rank < draw.capacity)),
            [&](const uint) { elements[first + rank] = stored(element, scatter_attitude(scatter, element, scatter_stream(scatter, read, element.site)), lattice); });
    });
}

[[kernel]] void population_part(device population_element* const elements [[buffer(0)]],
    constant population_emission& emission [[buffer(1)]],
    constant population_draw& draw [[buffer(2)]],
    const device uchar* const fields [[buffer(3)]]) {
    const uint index = grid_index().x;
    const auto crowded = [&] {
        return population_crowded(emission.population, scattered(elements[index]), emission.clearance, emission.contact, followed_elements(fields, emission), followed_clusters(fields, emission));
    };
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

[[kernel]] void population_sprites(device effect_sprite* const sprites [[buffer(0)]],
    device uint& shown [[buffer(1)]],
    constant population_draw& draw [[buffer(2)]],
    const device population_element* const elements [[buffer(3)]],
    constant effect_population_sprites& drawing [[buffer(4)]],
    const metal::texture2d<float, metal::access::read> colors [[texture(0)]]) {
    const uint index = grid_index().x;
    const uint count = metal::min3(draw.count, draw.capacity, drawing.capacity);
    const auto inverted = [](const metal::float2x2 turn) { return metal::float2x2(float2(turn[1].y, -turn[0].y), float2(-turn[1].x, turn[0].x)) * (1.0F / metal::determinant(turn)); };
    const auto placed = [&] {
        const population_sprite look = drawing.drawn;
        const population_element element = elements[index];
        const Scattered held = scattered(element);
        const Sprite stamp{look, nullptr, pixel_length(look.frame)};
        const metal::float3x2 frame = transform(look.frame);
        const metal::float2x2 pixels = inverted(metal::float2x2(frame[0], frame[1]));
        const Facing facing(unpacked_turn(element.attitude), look.thinness);
        const float nearer = stamp.lensed() ? metal::powr(metal::max(look.lens.spread, 1.0F), -held.draw.y) : 1.0F;
        const float size = held.size * nearer;
        const float opened = stamp.lensed() ? look.lens.iris.circumradius * look.lens.defocus * metal::abs(element.scale * nearer - look.lens.focus) : 0.0F;
        const metal::float2x2 axes = pixels * inverted(metal::float2x2(facing.local(float2(1.0F, 0.0F)), facing.local(float2(0.0F, 1.0F)))) * size;
        const float4 fill = ramp_sample(colors, 0U, look.colors, 0.0F, held.draw.x);
        const float presence = stamp.framed(held, stamp.reach(held.size, element.scale)) ? held.share * fill.a : 0.0F;
        return effect_sprite{
            .place = pixels * (held.site + stamp.swayed(held.site) - frame[2]),
            .depth = 1.0F / element.scale,
            .number = element.key,
            .axes = float4(axes[0], axes[1]),
            .slope = float2(0.0F),
            .blur = opened / stamp.pixel,
            .softness = look.softness,
            .travel = float3(0.0F),
            .shape = drawing.shape,
            .picture = drawing.picture,
            .light = presence * held.gain * fill.rgb,
            .opacity = presence * (1.0F - look.additivity)
        };
    };
    index < count ? void(sprites[index] = placed()) : void();
    index == 0U ? void(shown = count) : void();
}
