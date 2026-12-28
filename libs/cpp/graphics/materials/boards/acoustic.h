#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/aggregates/embedded_fibers.h"
#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/layouts/fixings.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/surfaces/sheets.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 1.0F) SUBJECT(form) material_acoustic_tile {
    material_units tiles MEANING("Tiles in their frame, a joint as wide as its rail and as deep as a tile hangs below it, their crown the sag of a tile below 0");
    material_matrix body MEANING("Pressed mineral fiber, gypsum or metal with its coat");
    material_embedded_fibers wool MEANING("Strands of wood wool bound with cement or magnesite");
    material_spots fissures MEANING("Long pits torn into the wet face");
    material_spots pinholes MEANING("Holes needled into it to let sound in");
    material_fixings perforation MEANING("Where holes are punched, a plain border left around them");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Half the width of a punched hole, 0 for none") USUAL(0.001F, 0.006F);
    float corner PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that half its corners are rounded by, 1 for a round hole and 0 for a square one");
    float bore PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Depth of a punched hole down to the fleece behind it") USUAL(0.001F, 0.015F);
    material_constituent fleece MEANING("Fleece or void behind the holes, the shadow of an open one where none is stated");
    material_constituent rail MEANING("Enamel on the frame, the backing showing where no rail is stated");
    material_constituent fitting MEANING("Lamp or vent cover, finished like the frame where none is stated");
    float rail_rise PARAMETER(parameter_unit_meter, -0.1F, 0.1F, "Height of the rail above the bottom of the gap") USUAL(0.0F, 0.01F);
    float fitting_rise PARAMETER(parameter_unit_meter, -0.1F, 0.1F, "Height of a fitting above the face of the tiles") USUAL(-0.01F, 0.01F);
    float luminance PARAMETER(parameter_unit_candela_per_square_meter, 0.0F, 100000.0F, "Luminance of the light leaving the cover, tinted by its color") USUAL(0.0F, 6000.0F);
    simd_float2 fittings PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Tiles from one fitting to the next, along and up, 0 for none") USUAL(0.0F, 12.0F);
    STAGE
} material_acoustic_tile;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_acoustic_tile::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state tile = recessed(tiles.laid(held));
    const auto fitted = [&] {
        const float2 place = float2(int3(tile.unit.address).xy);
        return metal::all(place - fittings * metal::floor(place / fittings) < 1.0F);
    };
    const auto frame = [&]() __attribute__((always_inline)) { return rail.stated() ? rail.surface() : held.surface; };
    const auto covered = [&]() __attribute__((always_inline)) {
        const auto cover = fitting.stated() ? fitting.surface() : frame();
        const float3 tint = luminance > 0.0F ? safe_div(cover.base.rgb, float3(::luminance(cover.base.rgb)), float3(1.0F)) : cover.base.rgb;
        const auto panel = with<&shading_surface_properties::emission>(cover, float4(tint, luminance));
        const bool bare = !fitting.stated() && !rail.stated();
        return tile
            .with<&Surface_state::surface, &Surface_state::color_ior, &Surface_state::soaked, &Surface_state::constituent>(
                panel, bare ? held.color_ior : 1.0F, bare ? held.soaked : graphics::shading::Soaked_face{}, 2U)
            .raised(fitting_rise);
    };
    const auto punched = [&](const Surface_state face) __attribute__((always_inline)) {
        constexpr float3 shadow(0.02F);
        const Dual<2> hole = perforation.nearest(tile).covered(radius, corner * radius);
        const auto behind = fleece.stated() ? fleece.surface() : dielectric_surface(shadow, 1.0F);
        return hole.value > 0.0F ? face.replaced(behind, hole, 3U, 1.0F).with<&Surface_state::pore_depth>(face.pore_depth + (bore - face.pore_depth) * hole).raised(-hole * bore) : face;
    };
    const Dual<2> open = unit_coverage(-tile.edge);
    const auto framed = [&]() __attribute__((always_inline)) {
        return tile
            .with<&Surface_state::surface, &Surface_state::color_ior, &Surface_state::soaked, &Surface_state::stock, &Surface_state::constituent>(
                frame(), rail.stated() ? 1.0F : held.color_ior, rail.stated() ? graphics::shading::Soaked_face{} : held.soaked, held.site, 1U)
            .raised(rail_rise);
    };
    const auto faced = [&]() __attribute__((always_inline)) {
        const bool replaced = metal::all(fittings > 0.0F) && fitted();
        const Surface_state face = replaced ? covered() : punched(pinholes.settled(fissures.settled(tile >> body >> wool)));
        return open.value > 0.0F ? blended(face, framed(), open) : face;
    };
    return pierced(open.value < 1.0F ? faced() : framed());
}

#endif
