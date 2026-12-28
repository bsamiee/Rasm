#pragma once

#include "graphics/materials/coatings/dye.h"
#include "graphics/materials/coatings/films.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/textiles/stitching.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "hide.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.1F) material_leather_finish {
    float load PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pores between fibers that wax or oil fills, which deepens the color");
    float ior PARAMETER(parameter_unit_one, 1.0F, 2.0F, "Index of refraction of the dressing");
    float pull PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the dressing bending drives out of strained creases, which pales them");
    float rubbing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the dye worn from strained creases and high domes");
    float burnish PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness handling polished from the domes");
    float haze PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the reflection a wider lobe takes, as fibers stand in the wax") USUAL(0.0F, 0.6F);
    float haze_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of that lobe between the roughness and 1");
    STAGE
} material_leather_finish;

typedef struct ROLE(finish, 0.05F) material_perforation {
    material_rows rows MEANING("Rows the punch follows");
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction from one row to the next");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Radius of a hole, 0 for whole leather") USUAL(0.0003F, 0.002F);
    float lip PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width over which the punch drew the edge down");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Thickness of the leather") USUAL(0.0006F, 0.003F);
    float backing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Opacity of the lining seen through a hole");
    packed_float3 lining COLOR("Color of that lining, linear Rec.709");
    float lining_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of that lining");
    STAGE
} material_perforation;

typedef struct ROLE(substance, 0.1F) material_leather {
    material_hide hide;
    material_emboss emboss;
    material_dye dye;
    material_leather_finish dressing;
    material_coating finish MEANING("Pigment, resin or lacquer over the dressed grain");
    material_perforation perforation;
    material_quilting quilting;
    STAGE
} material_leather;

#ifdef __METAL_VERSION__

#include "graphics/materials/textiles/yarn.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/gradient_noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/properties.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FINISH]

inline auto material_leather_finish::operator()(const Surface_state held) const -> Surface_state {
    const float dome = 1.0F - held.pores.value;
    const float crest = metal::saturate(held.wear + dome * dome);
    const Surface_state rubbed = rubbing > 0.0F ? redyed(held, [&](const float3 dye) { return dye * (1.0F - rubbing * crest); }) : held;
    const auto filled = load > 0.0F ? wetted(rubbed.surface, load, 1.0F - pull * held.wear, ior) : rubbed.surface;
    return held.with<&Surface_state::surface>(with<&metal_surface_properties::coat,
        &metal_surface_properties::coat_roughness,
        &metal_surface_properties::coat_ior,
        &metal_surface_properties::roughness,
        &metal_surface_properties::haze,
        &metal_surface_properties::haze_spread>(filled, held.surface.coat, held.surface.coat_roughness, held.surface.coat_ior, held.surface.roughness * (1.0F - burnish * dome), haze, haze_spread));
}

// --- [PERFORATION]

inline auto material_perforation::operator()(const Surface_state held) const -> Surface_state {
    const auto punched = [&] {
        const material_pelt sheet{.heading = turn};
        const Row_element hole = rows.nearest(sheet.mapped(held.site, 0U), 0.0F, 0U);
        const Dual<2> outside = length(hole.along, hole.across) - radius;
        const float seen = noise_visibility(0.5F * held.site.footprint() / radius);
        const float crowd = rows.parts(1.0F) * M_PI_F * radius / (rows.pitch.x * rows.pitch.y);
        const Dual<2> open = mix(Dual<2>(metal::min(crowd * radius, 1.0F)), coverage(outside), seen);
        const Dual<2> bent = lip > 0.0F ? exp(max(outside, 0.0F) * (-1.0F / lip)) * (-lip * seen) + held.site.hidden(crowd * lip, seen) : Dual<2>();
        const auto cloth = with<&metal_surface_properties::opacity>(dielectric_surface(float3(lining), lining_roughness), backing);
        const Dual<2> height = held.height + mix(bent, Dual<2>(-thickness), open);
        const Dual<2> coat = height + (held.coat - held.height) * (1.0F - open);
        const float visible = held.local_visibility * (1.0F - backing * open.value * fiber_horizon(thickness, radius));
        return held
            .with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::height, &Surface_state::coat, &Surface_state::edge, &Surface_state::pores, &Surface_state::local_visibility>(
                phase_mixed(held.surface, cloth, open.value), held.constituent + uint(open.value > 0.5F), height, coat, max(held.edge, -outside), mix(held.pores, 1.0F - backing, open), visible);
    };
    return radius > 0.0F && rows.laid() ? punched() : held;
}

// --- [LAYERING]

inline auto material_leather::operator()(const Surface_state held) const -> Surface_state {
    const bool filmed = finish.film.thickness > 0.0F;
    const auto coated = [&](const Surface_state pressed, const Dual<2> wear) {
        const Leveled_substrate under = leveled(held, filmed ? finish.film.leveling : 0.0F, pressed, [&](const Surface_state raw) { return raw >> hide >> emboss; });
        return quilting.over(under.substrate, [&](const Surface_state strained) {
            const Surface_state dressed = strained >> dye >> dressing;
            return (filmed ? finish.over(dressed, under.smoothed_height, max(wear, dressed.wear)) : dressed) >> perforation;
        });
    };
    return hide.over(held, [&](const Surface_state tanned, const Dual<2> wear) { return emboss.over(tanned, wear, coated); });
}

#endif
