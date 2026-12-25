#pragma once

#include "../../shading/parameter.h"
#include "../aggregates/matrix.h"
#include "../layouts/units.h"
#include "../stage.h"
#include "../structure/fractures.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 1.0F) material_acoustic_tile {
    material_units tiles MEANING("Tiles in their frame, a joint as wide as its rail and as deep as a tile hangs below it");
    material_matrix body MEANING("Pressed fibers with their coat");
    material_spots fissures MEANING("Long pits torn into the wet face");
    material_spots pinholes MEANING("Holes needled into it to let sound in");
    material_constituent rail MEANING("Enameled metal of the frame, its relief the height it stands above the gap");
    material_constituent fitting MEANING("Cover of a lamp or vent that takes the place of a tile");
    simd_float2 fittings PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Tiles from one fitting to the next, along and up, 0 for none") USUAL(0.0F, 12.0F);
    float luminance PARAMETER(parameter_unit_candela_per_square_meter, 0.0F, 100000.0F, "Light a fitting gives") USUAL(0.0F, 6000.0F);
    STAGE
} material_acoustic_tile;

#ifdef __METAL_VERSION__

#include "../../shading/primitives.h"
#include "../composition.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_acoustic_tile::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state tile = tiles(held);
    const float2 place = metal::floor((held.site.point.xy - tiles.origin) / (tiles.size + tiles.joint));
    const bool fitted = metal::all(fittings > 0.0F) && metal::all(place - fittings * metal::floor(place / fittings) < 1.0F);
    const auto covered = [&] {
        return tile.with<&Surface_state::surface, &Surface_state::constituent>(with<&metal_surface_properties::emission>(surfaced(fitting), float4(float3(fitting.color), luminance)), 2U);
    };
    const Surface_state face = fitted ? covered() : tile >> body >> fissures >> pinholes;
    const Dual<2> open = coverage(-tile.edge);
    const auto framed = [&] { return blended(face, tile.with<&Surface_state::surface, &Surface_state::stock, &Surface_state::constituent>(surfaced(rail), held.site, 1U).raised(rail.relief), open); };
    return open.value > 0.0F ? framed() : face;
}

#endif
