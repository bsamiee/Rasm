#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/texel.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/sample.h"
#include "graphics/shading/fields/site.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(field, 1.0F) material_reading {
    material_property property MEANING("Property read, every lane of it in its own unit");
    uint32_t surface SURFACE("Surface it is read off");
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} material_reading;

static_assert(sizeof(material_reading) == 8U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Read>
inline auto material_reading::operator()(const Field_site, const Read read) const -> Field_sample {
    const Surface_state held = read.surface(surface);
    const auto& around = held.surroundings;
    const auto varied = [](const float number, const float variance) { return Field_sample(Dual<2>(number, float2(0.0F), metal::float2x2(0.0F), variance)); };
    switch (uint(property)) {
    case material_property_height:
        return held.height;
    case material_property_coat_height:
        return held.coat;
    case material_property_edge_distance:
        return held.edge;
    case material_property_pores:
        return held.pores;
    case material_property_pore_depth:
        return held.pore_depth;
    case material_property_moisture:
        return held.moisture.field();
    case material_property_hardness:
        return held.hardness;
    case material_property_heat:
        return varied(held.heat, held.spread.heat);
    case material_property_wear:
        return varied(held.wear, held.spread.wear);
    case material_property_deposit:
        return varied(held.deposit, held.spread.deposit);
    case material_property_oxide:
        return varied(held.oxide, held.spread.oxide);
    case material_property_recess:
        return held.recess;
    case material_property_leveled:
        return held.leveled.field();
    case material_property_constituent_cleavage:
        return held.constituent_cleavage;
    case material_property_constituent_edge:
        return held.constituent_edge;
    case material_property_joint_width:
        return held.gap;
    case material_property_worn:
        return Dual<2>(held.taken);
    case material_property_loose:
        return around.loose;
    case material_property_water:
        return around.water;
    case material_property_visibility:
        return around.visibility.field() * held.local_visibility;
    }
    const material_texel texel = texel_of(held, 1.0F);
    const auto row = [&](const uint wanted) { return each_row(texel, [&](const uint index, const float4 stored) { return metal::select(float4(0.0F), stored, bool4(index == wanted)); }); };
    return Field_sample(property_value(row, uint(property)));
}

#endif
