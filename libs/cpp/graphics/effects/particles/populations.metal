#include <metal_stdlib>

#include "data/parameters/parameter.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"
#include "graphics/vector/drawings.h"
#include "populations.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Population_fields {
    Field_textures textures;
    metal::float3x2 within;

    auto extent() const -> float2 { return textures.extent(); }

    auto picture(const uint slot) const -> Texture_picture { return textures.picture(slot); }

    [[gnu::always_inline]] auto placed(const Field_site at, const field_basis basis) const -> Field_site {
        const auto shown = [&]() __attribute__((always_inline)) {
            const metal::float3x3 share(float3(within[0], 0.0F), float3(within[1], 0.0F), float3(0.0F, 0.0F, 1.0F));
            const Field_site turned(share * at.location(), at.time, at.shutter);
            return with<&Field_site::point>(turned, turned.point + float3(within[2], 0.0F));
        };
        return basis == field_basis_frame ? shown() : at;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <bool Varied, typename Use>
[[gnu::always_inline]] static inline auto followed(const device uchar* const fields, constant effect_population_emission& emission, const Use use) {
    const auto within = transform(emission.within);
    if constexpr (Varied) {
        const Population_fields host{Field_textures::behind(fields, float2(1.0F)), within};
        const Field_site origin(Surface_location{float3(0.0F), float3(0.0F), float3(0.0F)}, emission.population.elements.time);
        const auto read = [&](const uint first) __attribute__((always_inline)) {
            return Scatter_fields{static_cast<const device void*>(fields), shared_fields(fields_form), host, origin, metal::float2x3(float3(1.0F, 0.0F, 0.0F), float3(0.0F, 1.0F, 0.0F)), first};
        };
        return use(read(__builtin_offsetof(effect_population_scatter, elements)), read(__builtin_offsetof(effect_population_scatter, clusters)));
    } else {
        const Population_guide read{Scatter_plain{}, within, float4(0.0F)};
        return use(read, read);
    }
}

template <bool Varied, typename Store>
[[gnu::always_inline]] static inline auto emitted(constant effect_population_emission& emission, const device uchar* const fields, const uint3 cell, const Store store) -> uint {
    const float2 origin(emission.origin);
    const Population_view view{.at = origin + (float2(cell.xy) + 0.5F) * emission.tile, .stratum = int(cell.z)};
    const auto reach = [&](const float, const float, const Scatter_lattice) { return M_SQRT1_2_F * emission.tile; };
    return followed<Varied>(fields, emission, [&](const auto elements, const auto clusters) __attribute__((always_inline)) {
        const auto owned = [&](const uint held, const Scatter_element element, const float2, const Scatter_lattice lattice) {
            const bool inside = metal::all(metal::floor((element.site - origin) / emission.tile) == float2(cell.xy));
            return inside ? (store(held, element, lattice, elements), held + 1U) : held;
        };
        return Population{emission.population}.fold(view, reach, elements, clusters, 0U, owned);
    });
}

static inline auto packed_turn(const float4 turn) -> uint {
    const float4 size = metal::abs(turn);
    const uint widest = size.w >= metal::max3(size.x, size.y, size.z) ? 3U : size.x >= metal::max(size.y, size.z) ? 0U : size.y >= size.z ? 1U : 2U;
    const float3 rest(turn[widest == 0U ? 1U : 0U], turn[widest < 2U ? 2U : 1U], turn[widest == 3U ? 2U : 3U]);
    return (metal::pack_float_to_snorm10a2(float4(rest * metal::copysign(M_SQRT2_F, turn[widest]), 0.0F)) & 0x3FFFFFFFU) | (widest << 30U);
}

static inline auto thread_place(constant effect_population_emission& emission, const uint3 cell) -> uint { return (cell.z * emission.tiles + cell.y) * emission.tiles + cell.x; }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_EFFECT(effect_population_layer);

template <bool Varied>
[[kernel]] void population_count(device uint* const counts [[buffer(0)]], constant effect_population_emission& emission [[buffer(1)]], const device uchar* const fields [[buffer(2)]]) {
    const uint3 cell = grid_index();
    counts[thread_place(emission, cell)] = emitted<Varied>(emission, fields, cell, [](const auto...) {});
}

INSTANTIATE("population_count", kernel, population_count, true);
INSTANTIATE("population_count_plain", kernel, population_count, false);

[[kernel]] void population_found(device uint& count [[buffer(0)]], const device uint& total [[buffer(1)]]) { count = total; }

template <bool Varied>
[[kernel]] void population_emit(device effect_population_element* const elements [[buffer(0)]],
    const device uint* const starts [[buffer(1)]],
    constant effect_population_emission& emission [[buffer(2)]],
    const device uchar* const fields [[buffer(3)]]) {
    const uint3 cell = grid_index();
    const Scatter scatter(emission.population.elements);
    const uint first = starts[thread_place(emission, cell)];
    emitted<Varied>(emission, fields, cell, [&](const uint rank, const Scatter_element element, const Scatter_lattice lattice, const thread auto& read) {
        const auto stored = [&]() -> effect_population_element {
            return {
                {metal::pack_float_to_unorm2x16(element.draw.xy), metal::pack_float_to_unorm2x16(element.draw.zw)},
                packed_turn(scatter.attitude(element, read)),
                element.site,
                element.size,
                element.gain,
                element.magnitude,
                element.share,
                element.age,
                lattice.depth,
                lattice.scale,
                element.key
            };
        };
        first + rank < emission.capacity ? void(elements[first + rank] = stored()) : void();
    });
}

INSTANTIATE("population_emit", kernel, population_emit, true);
INSTANTIATE("population_emit_plain", kernel, population_emit, false);

template <bool Varied>
[[kernel]] void population_part(device effect_population_element* const elements [[buffer(0)]],
    const device uint& count [[buffer(1)]],
    constant effect_population_emission& emission [[buffer(2)]],
    const device uchar* const fields [[buffer(3)]]) {
    const uint index = grid_index().x;
    const auto crowded = [&] {
        const effect_population_element held = elements[index];
        const Scatter_element element{.site = float2(held.site), .size = held.size, .key = held.key};
        return followed<Varied>(fields, emission, [&](const auto beside, const auto clusters) __attribute__((always_inline)) {
            return Population{emission.population}.crowds(element, emission.clearance, emission.contact, beside, clusters);
        });
    };
    (index < count && crowded()) ? void(elements[index].share = 0.0F) : void();
}

INSTANTIATE("population_part", kernel, population_part, true);
INSTANTIATE("population_part_plain", kernel, population_part, false);

[[kernel]] void population_marks(device vector_placement* const placements [[buffer(0)]],
    const device effect_population_element* const elements [[buffer(1)]],
    const device uint& count [[buffer(2)]],
    const constant packed_float3x2& within [[buffer(3)]],
    const constant effect_population_marks& marks [[buffer(4)]],
    metal::texture2d<float> density [[texture(0)]],
    metal::texture2d<float> directions [[texture(1)]],
    metal::texture2d<float> outline [[texture(2)]],
    metal::texture2d<float> lines [[texture(3)]]) {
    constexpr metal::sampler lookup(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const uint index = grid_index().x;
    const auto placed = [&] {
        const effect_population_element element = elements[index];
        const float2 point(element.site);
        const metal::float3x2 frame = transform(within);
        const float2 uv = frame * float3(point, 1.0F);
        const float chance = metal::is_null_texture(density) ? 1.0F : density.sample(lookup, uv).x;
        const float inside = metal::is_null_texture(outline) ? INFINITY : -outline.sample(lookup, uv).x;
        const float near = marks.reach > 0.0F ? metal::saturate(1.0F - inside / marks.reach) : 0.0F;
        const float radius = element.size * metal::max(0.0F, 1.0F + marks.weight * near);
        const auto clear = [&] {
            const float2 extent = float2(texture_extent(lines));
            const float scale = footprint_width(metal::float2x2(frame[0] * extent, frame[1] * extent));
            return lines.sample(lookup, uv).x >= marks.margin + radius * scale;
        };
        const bool keep = inside >= 0.0F && radius > 0.0F && element.share > 0.0F && unit_draws(element.key).x < chance && (metal::is_null_texture(lines) || clear());
        const auto stamp = [&] {
            const float2 way = metal::is_null_texture(directions) ? float2(1.0F, 0.0F) : directions.sample(lookup, uv).xy;
            const float heading = metal::any(way != 0.0F) ? metal::precise::atan2(way.y, way.x) : 0.0F;
            const float2 axis = radius * bearing(heading + marks.angle);
            return vector_placement{{{axis, float2(-axis.y, axis.x), point}}, packed_float4(1.0F, 1.0F, 1.0F, metal::saturate(element.gain * element.share))};
        };
        return keep ? stamp() : vector_placement{};
    };
    placements[index] = index < count ? placed() : vector_placement{};
}

[[kernel]] void population_relax(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> sites [[texture(1)]],
    constant effect_population_relaxation& relaxation [[buffer(0)]]) {
    const uint2 position = grid_position();
    const auto drawn = [&] {
        const float2 offset = unit_draws(int4(int2(position), 0, 0), relaxation.seed).xy - 0.5F;
        return float4(offset, Scatter::even_rank(0.5F, int3(int2(position), 0), relaxation.seed, 1.0F), 1.0F);
    };
    const auto relaxed = [&] {
        const float4 held = sites.read(position);
        const float2 push = fold(Steps<effect_population_neighbors>(), float2(0.0F), [&](const uint index, const float2 sum) {
            const int2 step = int2(uint2(index % effect_population_span, index / effect_population_span)) - int(effect_population_radius);
            const float2 apart = held.xy - (float2(step) + texel(sites, int2(position) + step, shading_texture_wrap_periodic, shading_texture_wrap_periodic).xy);
            const float distance = metal::length(apart);
            const float near = metal::max(1.0F - distance / relaxation.reach, 0.0F);
            return metal::all(step == 0) || distance == 0.0F ? sum : sum + apart * (near * near / distance);
        });
        return float4(metal::clamp(held.xy + push * metal::min(relaxation.step / metal::max(metal::length(push), FLT_MIN), relaxation.step), -1.0F, 1.0F), held.zw);
    };
    output.write(metal::is_null_texture(sites) ? drawn() : relaxed(), position);
}
