#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/gathering.h"
#include "graphics/shading/fields/sample.h"
#include "graphics/shading/fields/site.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_population {
    float reach PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between changes in the local population, 0 for independent pieces");
    float coherence PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Correlation of a piece's draw with the population at its position");
#ifdef __METAL_VERSION__
    auto rank(const float own, const float2 center, const float2 period, const uint seed) const -> float;
#endif
} material_population;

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

typedef struct ROLE(field, 1.0F) material_identity {
    material_identity_source source;
    uint32_t named WORD("Lot, kind or other key that gives 1 and every other 0, none to draw a number for each");
    uint32_t seed SEED("Draw of the whole population");
    material_population population MEANING("How closely the draw of a piece keeps to those around it");
    uint32_t surface SURFACE("Surface whose pieces are drawn for");
#ifdef __METAL_VERSION__
    auto key(const thread Surface_state& held) const -> uint;
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} material_identity;

static_assert(sizeof(material_identity) == 24U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_population::rank(const float own, const float2 center, const float2 period, const uint seed) const -> float {
    return gathered_draw(own, center, float2(reach), coherence, period, seed);
}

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
inline auto material_identity::operator()(const Field_site, const Read read) const -> Field_sample {
    const Surface_state held = read.surface(surface);
    const uint own = key(held);
    const auto drawn = [&] {
        const uint owner = mixed_word(mixed_word(held.object.object) + held.object.instance);
        const float4 draw = unit_draws(own, seed, uint(source), owner);
        const float rank = population.rank(draw.x, float3(held.unit.center).xy, float2(held.unit.period), branch(seed, 1U));
        return float4(rank, normal_quantile(rank), draw.y, draw.z);
    };
    return Field_sample(named != 0U ? float4(float(own == named), 0.0F, 0.0F, 0.0F) : drawn());
}

#endif
