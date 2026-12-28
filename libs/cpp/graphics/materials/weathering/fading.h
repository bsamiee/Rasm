#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/fibers/strands.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(wear, 0.3F) SUBJECT(age) material_fading {
    packed_float3 undyed COLOR("Color left once light took all it can, linear Rec.709");
    float years PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time the face stood in the light, a face opened later having had less") USUAL(0.0F, 50.0F);
    float brightness PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Light that reaches the place over open daylight: 1 outdoors, 0.17 beside a window, 0.0017 in a gallery") USUAL(0.001F, 1.0F);
    float filtered PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ultraviolet kept from it, near half by window glass and all by a museum's filter");
    packed_float3 lightfastness PARAMETER(
        parameter_unit_one, 0.0F, 12.0F, "Blue Wool class of what takes up red, green and blue light: 1 pales in a day outdoors, 8 in a year, 0 for a color that never fades") USUAL(1.0F, 8.0F);
    float hidden PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that time something hung or stood before the face. A field paints its outline");
    float chalking PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time in open daylight after which the binder at the face has perished and left it matte, 0 for one that lasts") USUAL(0.0F, 20.0F);
    float holding PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time in open daylight a stabilizer holds before that binder begins to perish") USUAL(0.0F, 10.0F);
    float whitening PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Light that the matter it leaves loose scatters over what the sound face does, 0 where chalk is wiped away") USUAL(0.0F, 1.0F);
    float yellowing PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Blue light a resin comes to absorb in each year of open daylight over what it scatters") USUAL(0.0F, 0.2F);
    float amber PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Additional blue absorption over scattering at the limit of dark storage, reversible on exposure");
    float darkening PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time to reach 63 percent of that limit in darkness, 0 for none");
    float clearing PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Open daylight needed to clear 63 percent of the reversible color, 0 for none");
    material_strands crazes MEANING("Cracks of the face once it has perished for as long again as the stabilizer held, none at a density of 0");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the crazes run in, across the pull that opened them");
    float glinting PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Light a craze scatters over what the sound face does") USUAL(0.0F, 8.0F);
    float even PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of it that reaches hollows as freely as crests, as heat and ozone do");
    float sun PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light that comes straight from the sun, the rest from open sky") USUAL(0.0F, 0.8F);
    float lean PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Angle between straight up and the middle of the sun's path") USUAL(0.3F, 1.2F);
    float heading PARAMETER(parameter_unit_radian,
        -3.1415927F,
        3.1415927F,
        "Way that middle leans, turned around up from the right of whoever faces a wall, the right of a picture of a floor, or the x of an object, clockwise from above");
    float rubbing PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Further loss on crests that hands and washing rub, as the logarithm of the color left") USUAL(0.0F, 2.0F);
    float crest PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Radius of a crest rubbed as hard as an edge, rounder ones wearing less") USUAL(0.00005F, 0.002F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of the light taken") USUAL(0.0F, 0.6F);
    material_loss_sizes sizes MEANING("Places that fade and chalk together");
    uint32_t seed SEED("Draw of the exposure");
    STAGE
} material_fading;

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline float material_fading_dose(const float lightfastness, const float filtered) { return __builtin_expf(0.310F * filtered - 1.514F + (0.900F + 0.259F * filtered) * (lightfastness - 1.0F)); }

#ifdef __METAL_VERSION__

#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto incident_daylight(const Surface_state& held, const float sun, const float lean, const float heading) -> float {
    constexpr float path = 0.4F;
    const Surface_surroundings around = held.surroundings;
    const float3 toward = held.toward(lean, heading);
    const float open = metal::saturate(around.visibility.value * held.local_visibility);
    const float past = metal::dot(toward, around.sky) - metal::sqrt(1.0F - open);
    const float struck = metal::max(metal::dot(slope_normal(metric_relief(held.site, held.height).slope), toward), 0.0F) * smootherstep(-path, path, past);
    return metal::mix(open, struck, sun);
}

[[gnu::always_inline]] inline auto material_fading::operator()(const Surface_state held) const -> Surface_state {
    constexpr float daylight_year = 90.0F;
    constexpr float noticed = 0.04F;
    constexpr float behind_glass = 1.585F;
    constexpr float absorption_tail = 0.05F;
    const float duration = metal::min(years, held.age);
    const float light = duration * brightness * (1.0F - hidden) * metal::mix(incident_daylight(held, sun, lean, heading), 1.0F, even)
                        * (sizes.rate(held, seed) * uneven(sizes.field(held.stock, seed, patch_wavelength), unevenness)).value;
    const float crown = metal::saturate(held.shape(crest).convexity.x * crest);
    const auto kept = [&](const float lasting) __attribute__((always_inline)) {
        const float dose = lasting > 0.0F ? light * daylight_year * noticed / material_fading_dose(lasting, filtered) : 0.0F;
        return metal::exp(-dose - rubbing * crown);
    };
    const float3 left(kept(lightfastness.x), kept(lightfastness.y), kept(lightfastness.z));
    const float struck = light * metal::powr(1.0F - filtered, behind_glass);
    const float open = metal::max(struck - holding, 0.0F);
    const float loosened = safe_div(open, chalking);
    const float perished = -expm1(-loosened);
    const Band_spectrum bare = Pigment::from(float3(undyed)).absorption;
    const Surface_state faded = redyed(held, [&](const Band_spectrum own) { return own * Band_spectrum(left.zzzy, left.yyxx) + bare * Band_spectrum(1.0F - left.zzzy, 1.0F - left.yyxx); });
    const float parted = crazes.active() ? metal::saturate(safe_div(open, holding, float(open > 0.0F))) : 0.0F;
    const Strand_sample cracks = parted > 0.0F ? crazes.sampled(straight_guide(held.site, direction, held.period)) : Strand_sample{};
    const float formed = safe_div(duration, darkening);
    const float reversible = amber * (formed * exprel(-formed - safe_div(light, clearing)));
    const float3 absorbed = (yellowing * struck + reversible) * metal::exp((rgb_wavelengths.z - rgb_wavelengths) / absorption_tail);
    const auto aged = turbid(faded.surface, whitening * loosened * (1.0F - held.wear) + glinting * parted * cracks.coverage(), Band_spectrum::reflecting(absorbed));
    const auto matte = with<&shading_surface_properties::roughness, &shading_surface_properties::diffuse_roughness, &shading_surface_properties::coat_roughness>(
        aged, mixed_roughness(aged.roughness, 1.0F, perished), metal::mix(aged.diffuse_roughness, 1.0F, perished), mixed_roughness(aged.coat_roughness, 1.0F, perished));
    return faded.with<&Surface_state::surface>(matte).raised(cracks.height * parted);
}

#endif
