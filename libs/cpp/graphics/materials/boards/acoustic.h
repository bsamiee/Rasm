#pragma once

#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/shading/parameter.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 1.0F) material_acoustic_tile {
    material_units tiles MEANING("Tiles in their frame, a joint as wide as its rail and as deep as a tile hangs below it");
    material_matrix body MEANING("Pressed fibers with their coat");
    material_spots fissures MEANING("Long pits torn into the wet face");
    material_spots pinholes MEANING("Holes needled into it to let sound in");
    material_constituent rail MEANING("Enamel on the frame, its relief the height above the gap, the backing showing where no rail is stated");
    material_constituent fitting MEANING("Lamp or vent cover, finished like the frame where none is stated, its relief measured from the tile face");
    float luminance PARAMETER(parameter_unit_candela_per_square_meter, 0.0F, 100000.0F, "Luminance of the light leaving the cover, tinted by its color") USUAL(0.0F, 6000.0F);
    simd_float2 fittings PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Tiles from one fitting to the next, along and up, 0 for none") USUAL(0.0F, 12.0F);
    STAGE
} material_acoustic_tile;

#ifdef __METAL_VERSION__

#include "graphics/materials/composition.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_acoustic_tile::operator()(const Surface_state held) const -> Surface_state {
    const Laid_unit laid = tiles.laid(held);
    const Surface_state tile = laid.state;
    const auto fitted = [&] {
        const Unit_module grid = tiles.module(held.period);
        const float2 place = metal::floor(laid.center / (grid.pitch * grid.stretch));
        return metal::all(place - fittings * metal::floor(place / fittings) < 1.0F);
    };
    const auto frame = [&] { return stated(rail) ? surfaced(rail) : held.surface; };
    const auto covered = [&] {
        const auto cover = stated(fitting) ? surfaced(fitting) : frame();
        const float3 tint = luminance > 0.0F ? safe_div(cover.base.rgb, float3(rec709_luma(cover.base.rgb)), float3(1.0F)) : cover.base.rgb;
        const auto panel = with<&metal_surface_properties::emission>(cover, float4(tint, luminance));
        return tile.with<&Surface_state::surface, &Surface_state::constituent>(panel, 2U).raised(fitting.relief);
    };
    const Dual<2> open = unit_coverage(-tile.edge);
    const auto framed = [&] { return tile.with<&Surface_state::surface, &Surface_state::stock, &Surface_state::constituent>(frame(), held.site, 1U).raised(rail.relief); };
    const auto faced = [&] {
        const Surface_state face = metal::all(fittings > 0.0F) && fitted() ? covered() : tile >> body >> fissures >> pinholes;
        return open.value > 0.0F ? blended(face, framed(), open) : face;
    };
    return laid.clipped(open.value < 1.0F ? faced() : framed());
}

#endif
