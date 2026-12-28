#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/field.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(field, 1.0F) SUBJECT(relief) material_shelter {
    metal_table_texture map SUPPLIED("Open sky measured over the relief of the surface");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Farthest relief that can stand before the sky") USUAL(0.001F, 1.0F);
    uint32_t surface SURFACE("Surface whose relief shelters");
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} material_shelter;

typedef struct ROLE(field, 1.0F) SUBJECT(relief) material_curvature {
    metal_table_texture map SUPPLIED("Convexity measured over the relief of the surface");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Size of the features told apart") USUAL(0.0005F, 0.1F);
    uint32_t surface SURFACE("Surface whose relief is measured");
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} material_curvature;

typedef struct ROLE(field, 1.0F) SUBJECT(relief) material_facing {
    float lean PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Angle of the direction away from straight up, as of driving rain") USUAL(0.0F, 1.2F);
    float heading PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Way it leans, turned around up from the right of the picture");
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

static_assert(sizeof(material_shelter) == 16U && sizeof(material_curvature) == 16U && sizeof(material_facing) == 12U && sizeof(material_edge) == 4U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Read>
inline auto material_shelter::operator()(const Field_site, const Read read) const -> Field_sample {
    const Field_sample sky = read.measured(map, float4(0.0F, 0.0F, 1.0F, 1.0F));
    return Field_sample(sky.value.wxyz, metal::float2x4(sky.slope[0].wxyz, sky.slope[1].wxyz));
}

template <typename Read>
inline auto material_curvature::operator()(const Field_site, const Read read) const -> Field_sample {
    return read.measured(map, float4(0.0F));
}

template <typename Read>
inline auto material_facing::operator()(const Field_site, const Read read) const -> Field_sample {
    const Surface_state held = read.surface(surface);
    const float cosine = metal::clamp(metal::dot(slope_normal(metric_relief(held.site, held.height).slope), held.surroundings.toward(lean, heading)), -1.0F, 1.0F);
    return Field_sample(float4(cosine, metal::acos(cosine), 0.0F, 0.0F));
}

template <typename Read>
inline auto material_edge::operator()(const Field_site, const Read read) const -> Field_sample {
    const Surface_state held = read.surface(surface);
    return {-held.edge, Dual<2>(held.corner_distance), Dual<2>(held.boundary_distance), Dual<2>(held.contact)};
}

#endif
