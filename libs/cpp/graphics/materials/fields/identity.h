#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/relief.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/sample.h"
#include "graphics/shading/fields/site.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_identity_source : uint32_t {
    material_identity_source_element MEANING("One brick, board, tile or crystal"),
    material_identity_source_part MEANING("Kind of the unit within its pattern"),
    material_identity_source_constituent MEANING("Substance in view"),
    material_identity_source_region,
    material_identity_source_lot MEANING("Batch the piece came from"),
    material_identity_source_piece MEANING("Fragment between cracks and cuts"),
    material_identity_source_object MEANING("Object and instance the host names")
} material_identity_source;

typedef struct ROLE(field, 1.0F) material_identity {
    material_identity_source source;
    uint32_t seed SEED("Draw of the whole population");
    material_population population MEANING("How closely the draw of a piece keeps to those around it");
    uint32_t surface SURFACE("Surface whose pieces are drawn for");
#ifdef __METAL_VERSION__
    auto key(const thread Surface_state& held) const -> uint;
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} material_identity;

static_assert(sizeof(material_identity) == 20U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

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
        return 0U;
    }
}

template <typename Read>
inline auto material_identity::operator()(const Field_site, const Read read) const -> Field_sample {
    const Surface_state held = read.surface(surface);
    const uint owner = mixed_word(mixed_word(held.object.object) + held.object.instance);
    const float4 draw = unit_draws(pcg(uint4(key(held), seed, uint(source), owner)));
    const float rank = population.rank(draw.x, float3(held.unit.center).xy, float2(held.unit.period), branch(seed, 1U));
    return Field_sample(float4(rank, normal_quantile(rank), draw.y, draw.z));
}

#endif
