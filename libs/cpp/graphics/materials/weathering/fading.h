#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(wear, 0.3F) material_fading {
    packed_float3 undyed COLOR("Color left once light took all it can, linear Rec.709");
    float years PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time the face stood in the light") USUAL(0.0F, 50.0F);
    float lifetime PARAMETER(parameter_unit_year, 0.01F, 1000.0F, "Time in which a face open to the whole sky and turned to the sun keeps 1/e of its color") USUAL(1.0F, 50.0F);
    float hidden PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that time something hung or stood before the face. A field paints its outline");
    float sun PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light that comes straight from the sun, the rest from open sky") USUAL(0.0F, 0.8F);
    float lean PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Angle between straight up and the middle of the sun's path") USUAL(0.3F, 1.2F);
    float heading PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Way that middle leans, turned around up from the right of the picture");
    float rubbing PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Further loss on crests that hands and washing rub, in lifetimes") USUAL(0.0F, 2.0F);
    float crest PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Radius of a crest rubbed as hard as an edge, rounder ones wearing less") USUAL(0.00005F, 0.002F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of the light taken") USUAL(0.0F, 0.6F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between places of strong and weak loss") USUAL(0.02F, 0.5F);
    uint32_t seed MEANING("Draw of the exposure");
    STAGE
} material_fading;

#ifdef __METAL_VERSION__

#include "graphics/materials/coatings/dye.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/surfaces/location.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto daylight(const Surface_state held, const float sun, const float lean, const float heading) -> float {
    constexpr float path = 0.4F;
    const Surface_surroundings around = held.surroundings;
    const float3 toward = around.toward(lean, heading);
    const float open = metal::saturate(around.visibility.value * held.local_visibility);
    const float past = metal::dot(toward * float3(1.0F, -1.0F, 1.0F), around.sky) - metal::sqrt(1.0F - open);
    const float struck = metal::max(metal::dot(slope_normal(metric_slope(held.site, held.height).xy), toward), 0.0F) * smootherstep(-path, path, past);
    return metal::mix(open, struck, sun);
}

inline auto material_fading::operator()(const Surface_state held) const -> Surface_state {
    const float crown = metal::saturate(held.shape(crest).convexity.x * crest);
    const float light = safe_div(years, lifetime) * (1.0F - hidden) * daylight(held, sun, lean, heading);
    const float dose = uneven(held.stock.point, reach, brownian, unevenness, held.stock.footprint(), seed) * (light + rubbing * crown);
    const Band_spectrum bare = Pigment::from(float3(undyed)).absorption;
    return redyed(held, [&](const Band_spectrum own) { return mix(bare, own, metal::exp(-dose)); });
}

#endif
