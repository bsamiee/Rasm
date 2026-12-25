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
    STAGE
} material_acoustic_tile;

#ifdef __METAL_VERSION__

#include "../../shading/primitives.h"
#include "../composition.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_acoustic_tile::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state tile = tiles(held);
    const Surface_state face = tile >> body >> fissures >> pinholes;
    const Dual<2> open = coverage(-tile.edge);
    const auto framed = [&] { return blended(face, tile.with<&Surface_state::surface, &Surface_state::stock, &Surface_state::constituent>(surfaced(rail), held.site, 1U).raised(rail.relief), open); };
    return open.value > 0.0F ? framed() : face;
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_acoustic_tile material_acoustic_tile_fissured = {
    .tiles =
        {.size = {0.576F, 0.576F},
            .joint = {0.024F, 0.024F},
            .depth = 0.008F,
            .cell = material_cell_stack,
            .cut = {10.0F, 10.0F, 1.0F},
            .tolerance = {.shift = {0.0006F, 0.0006F}, .tilt = {0.0015F, 0.0015F}, .thickness = 0.0004F, .reach = 0.05F, .span = 1.0F},
            .edge = {.width = 0.0015F, .depth = 0.0012F, .fullness = 1.0F},
            .turns = 4U,
            .seed = 1U},
    .body =
        {.color = {0.76F, 0.755F, 0.73F},
            .porosity = 0.6F,
            .relief = 0.00018F,
            .pitch = 0.006F,
            .persistence = 0.55F,
            .mottle = 0.015F,
            .patch = 0.1F,
            .marbling = 0.6F,
            .roughness = 0.92F,
            .seed = 2U},
    .fissures =
        {.color = {0.24F, 0.23F, 0.21F},
            .dark = {0.1F, 0.095F, 0.085F},
            .opacity = 0.75F,
            .size = 0.0032F,
            .share = 0.055F,
            .relief = -1.2F,
            .raggedness = 0.35F,
            .grading = 0.15F,
            .running = 5.0F,
            .roughness = 0.95F,
            .halvings = 2U,
            .seed = 3U},
    .pinholes =
        {.color = {0.09F, 0.085F, 0.08F},
            .dark = {0.05F, 0.048F, 0.045F},
            .opacity = 0.9F,
            .size = 0.0014F,
            .share = 0.03F,
            .relief = -2.0F,
            .grading = 0.1F,
            .roughness = 0.95F,
            .halvings = 1U,
            .seed = 4U},
    .rail = {.color = {0.8F, 0.8F, 0.79F}, .roughness = 0.35F, .ior = 1.5F, .relief = 0.0005F}
};
