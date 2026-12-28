#pragma once

#include "data/parameters/parameter.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/texel.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PROPERTIES]

typedef struct ROLE(field, 1.0F) material_reading {
    material_property property MEANING("Property read, every lane of it in its own unit");
    uint32_t surface SURFACE("Surface it is read off");
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} material_reading;

// --- [PIECES]

typedef enum material_identity_source : uint32_t {
    material_identity_source_element MEANING("One brick, board, tile or crystal"),
    material_identity_source_part MEANING("Part of the unit within its pattern"),
    material_identity_source_constituent MEANING("Substance in view"),
    material_identity_source_region,
    material_identity_source_lot MEANING("Batch the piece came from"),
    material_identity_source_piece MEANING("Fragment between cracks and cuts"),
    material_identity_source_object MEANING("Object and instance the host names"),
    material_identity_source_kind MEANING("Kind of the unit, as a stretcher, a header or a plug")
} material_identity_source;

typedef struct ROLE(field, 1.0F) SUBJECT(variation) material_identity {
    material_identity_source source;
    uint32_t named WORD("Lot, kind or other key that gives 1 and every other 0, none to draw a number for each");
    uint32_t seed SEED("Draw of the whole population");
    float reach PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance over which pieces draw alike, 0 for independent ones") USUAL(0.0F, 5.0F);
    float coherence PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Correlation of the draw of a piece with those around it");
    uint32_t surface SURFACE("Surface whose pieces are drawn for");
#ifdef __METAL_VERSION__
    auto key(const thread Surface_state& held) const -> uint;
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} material_identity;

// --- [SURROUNDINGS]

typedef struct ROLE(field, 1.0F) SUBJECT(relief) material_shelter {
    shading_texture_table map SUPPLIED("Open sky measured over the relief of the surface");
    shading_texture_table pieces SUPPLIED("Its mean over each piece, for the numbers a whole piece takes");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Farthest relief that can stand before the sky") USUAL(0.001F, 1.0F);
    uint32_t surface SURFACE("Surface whose relief shelters");
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} material_shelter;

typedef struct ROLE(field, 1.0F) SUBJECT(relief) material_curvature {
    shading_texture_table map SUPPLIED("Convexity measured over the relief of the surface");
    shading_texture_table pieces SUPPLIED("Its mean over each piece, for the numbers a whole piece takes");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Size of the features told apart") USUAL(0.0005F, 0.1F);
    uint32_t surface SURFACE("Surface whose relief is measured");
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} material_curvature;

typedef struct ROLE(field, 1.0F) SUBJECT(relief) material_facing {
    float lean PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Angle of the direction away from straight up, as of driving rain") USUAL(0.0F, 1.2F);
    float heading PARAMETER(parameter_unit_radian,
        -3.1415927F,
        3.1415927F,
        "Way it leans, turned around up from the right of whoever faces a wall, the right of a picture of a floor, or the x of an object, clockwise from above");
    uint32_t surface SURFACE("Surface whose face is measured");
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} material_facing;

typedef struct ROLE(field, 1.0F) material_edge {
    uint32_t surface SURFACE("Surface whose pieces are measured");
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} material_edge;

typedef struct ROLE(field, 1.0F) SUBJECT(form) LANES("distance", "share") material_piece_side {
    float direction PARAMETER(parameter_unit_radian,
        -3.1415927F,
        3.1415927F,
        "Way the side faces, counterclockwise from the length of its piece, a quarter turn for the upper one. A side that leans, as in a wedge, a triangle or a lozenge, runs out of a corner of the "
        "piece");
    uint32_t surface SURFACE("Surface whose pieces are measured");
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} material_piece_side;

static_assert(sizeof(material_reading) == 8U && sizeof(material_identity) == 24U && sizeof(material_shelter) == 24U && sizeof(material_curvature) == 24U && sizeof(material_facing) == 12U
              && sizeof(material_edge) == 4U && sizeof(material_piece_side) == 8U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PROPERTIES]

static inline auto sample_of(const Dual<2> held) -> Field_sample { return Field_sample(held); }

static inline auto sample_of(const Differential held) -> Field_sample { return Field_sample(held.field()); }

static inline auto sample_of(const Filtered held) -> Field_sample { return Field_sample(held.field()); }

static inline auto sample_of(const float held) -> Field_sample { return Field_sample(Dual<2>(metal::min(held, FLT_MAX))); }

static inline auto sample_of(const float2 held) -> Field_sample { return Field_sample(float4(held, 0.0F, 0.0F)); }

static inline auto sample_of(const float3 held) -> Field_sample { return Field_sample(float4(held, 0.0F)); }

#define HELD_READ(name, number, lanes, start, weight, type, member, ...) named == material_property_##name ? varied(sample_of(held.member)):
#define AROUND_READ(name, ...) named == material_property_##name ? sample_of(around.name):

template <typename Read>
[[gnu::always_inline]] inline auto material_reading::operator()(const Field_site, const Read read) const -> Field_sample {
    const Surface_state held = read.surface(surface);
    const auto& around = held.surroundings;
    const uint named = uint(property);
    const auto varied = [&](const Field_sample sample) { return with<&Field_sample::variance>(sample, sample.variance + held.varied(named)); };
    const auto shown = [&] {
        const material_texel texel = texel_of(held, 1.0F);
        const auto row = [&](const uint wanted) { return each_row(texel, [&](const uint index, const float4 stored) { return metal::select(float4(0.0F), stored, bool4(index == wanted)); }); };
        return Field_sample(property_value(row, named));
    };
    return named == material_property_visibility ? sample_of(around.visibility.field() * held.local_visibility) : MATERIAL_PROPERTIES(HELD_READ, AROUND_READ, NOTHING) shown();
}

// --- [PIECES]

inline auto material_identity::key(const thread Surface_state& held) const -> uint {
    switch (source) {
    case material_identity_source_element:
        return held.element;
    case material_identity_source_part:
        return held.part;
    case material_identity_source_constituent:
        return held.constituent;
    case material_identity_source_region:
        return held.surroundings.region;
    case material_identity_source_lot:
        return held.lot;
    case material_identity_source_piece:
        return held.element ^ held.pieces.finest().key;
    case material_identity_source_object:
        return held.object.object;
    case material_identity_source_kind:
        return held.unit.own.kind;
    }
}

template <typename Read>
[[gnu::always_inline]] inline auto material_identity::operator()(const Field_site, const Read read) const -> Field_sample {
    const Surface_state held = read.surface(surface);
    const uint own = key(held);
    const auto drawn = [&] {
        const uint owner = shading_mixed_word(shading_mixed_word(held.object.object) + held.object.instance);
        const float4 draw = unit_draws(own, seed, uint(source), owner);
        constexpr float2 upward(0.6F, 0.8F);
        const float3 center(held.unit.center);
        const float rank = correlated_draw(draw.x, center.xy + center.z * upward, float2(reach), coherence, held.period.length, branch(seed, 1U));
        return float4(rank, normal_quantile(rank), draw.y, draw.z);
    };
    return Field_sample(named != 0U ? float4(float(own == named), 0.0F, 0.0F, 0.0F) : drawn());
}

// --- [SURROUNDINGS]

template <typename Read>
[[gnu::always_inline]] inline auto material_shelter::operator()(const Field_site, const Read read) const -> Field_sample {
    const Field_sample sky = read.measured(map, pieces, uint(material_property_sky), radius);
    return Field_sample(sky.value.wxyz, metal::float2x4(sky.slope[0].wxyz, sky.slope[1].wxyz));
}

template <typename Read>
[[gnu::always_inline]] inline auto material_curvature::operator()(const Field_site, const Read read) const -> Field_sample {
    return read.measured(map, pieces, uint(material_property_convexity), radius);
}

template <typename Read>
[[gnu::always_inline]] inline auto material_facing::operator()(const Field_site, const Read read) const -> Field_sample {
    const Surface_state held = read.surface(surface);
    const float cosine = metal::clamp(metal::dot(slope_normal(metric_relief(held.site, held.height).slope), held.toward(lean, heading)), -1.0F, 1.0F);
    return Field_sample(float4(cosine, metal::acos(cosine), 0.0F, 0.0F));
}

template <typename Read>
[[gnu::always_inline]] inline auto material_edge::operator()(const Field_site, const Read read) const -> Field_sample {
    const Surface_state held = read.surface(surface);
    return {-held.edge, Dual<2>(held.corner_distance), Dual<2>(held.boundary_distance), Dual<2>(held.contact)};
}

template <typename Read>
[[gnu::always_inline]] inline auto material_piece_side::operator()(const Field_site, const Read read) const -> Field_sample {
    const Surface_state held = read.surface(surface);
    const float2 half_extent = float3(held.unit.half_extent).xy;
    const auto measured = [&]() -> Field_sample {
        const float2 facing = bearing(direction);
        const float2 reach = metal::abs(facing) * half_extent;
        const float farthest = metal::max(reach.x, reach.y);
        const Dual<2> inside = farthest - metal::min(reach.x, reach.y) - plane_axis(held.unit.within, facing);
        return {inside, inside * safe_div(0.5F, farthest)};
    };
    return present(half_extent) ? measured() : Field_sample(Dual<2>(FLT_MAX), Dual<2>(1.0F));
}

#endif
