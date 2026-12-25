#pragma once

#include "../../shading/substances.h"
#include "../aggregates/matrix.h"
#include "../coatings/films.h"
#include "brick.h"
#include "../layouts/joints.h"
#include "../layouts/units.h"
#include "../stage.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.15F) material_glaze {
    material_coating melt;
    material_spots spots MEANING("Crystals that gathered where bubbles broke");
    material_spots pinholes MEANING("Bubbles that broke as the melt set");
    STAGE

#ifdef __METAL_VERSION__
    template <typename Body>
    auto over(const Surface_state held, const Body body) const -> Surface_state;
#endif
} material_glaze;

typedef struct ROLE(substance, 0.6F) material_glazed_tile {
    material_matrix clay;
    material_forming forming;
    material_glaze glaze;
    material_units units;
    material_joint joint;
    material_matrix grout;
    STAGE
} material_glazed_tile;

enum { material_glazed_tile_clay = 0U, material_glazed_tile_glaze = 1U, material_glazed_tile_grout = 2U };

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Body>
inline auto material_glaze::over(const Surface_state held, const Body body) const -> Surface_state {
    return melt.over(held, body) >> spots >> pinholes;
}

inline auto material_glaze::operator()(const Surface_state held) const -> Surface_state { return held >> melt >> spots >> pinholes; }

inline auto material_glazed_tile::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state unit = units(held);
    const Surface_state piece = unit.with<&Surface_state::site, &Surface_state::constituent>(unit.stock, uint(material_glazed_tile_clay));
    const Surface_state fired = glaze.over(piece, [&](const Surface_state at) { return at >> clay >> forming; }).with<&Surface_state::site>(held.site);
    return pointed(fired, joint.bedded(unit).with<&Surface_state::constituent>(uint(material_glazed_tile_grout)) >> grout);
}

#endif
