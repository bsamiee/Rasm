#pragma once

#include "aging.h"
#include "compounds.h"
#include "foams.h"
#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/loss.h"
#include "graphics/materials/organic/embossing.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/weathering/handling.h"
#include "graphics/shading/primitives.h"
#include "mold_finish.h"
#include "molding.h"
#include "pressing.h"
#include "printing.h"
#include "tires.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_scuff_kinds = 2, material_bloom_kinds = 2 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.1F) material_molded {
    material_compound body;
    material_granules granules;
    material_foaming foam;
    material_embossing grain MEANING("Skin or cloth copied into the mold");
    material_etching etching;
    material_marks erosion MEANING("Craters sparks left in the mold, standing up on the part");
    material_bosses bosses;
    material_tire_face tread;
    material_molding molding;
    material_printing printing;
    material_stress_whitening dents;
    material_photoaging light;
    material_scratches scuffs MEANING("Single scratches, then bundles of hairlines, none at a density of 0")[material_scuff_kinds];
    material_bloom clouds MEANING("Rubbed places and films that rose to the face")[material_bloom_kinds];
    STAGE
} material_molded;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_molded::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state formed = held >> body >> granules >> foam >> grain >> etching >> erosion >> bosses >> tread >> molding >> printing >> dents >> light;
    const Surface_state scuffed =
        fold(Steps<material_scuff_kinds>(), formed, [&](const uint index, const Surface_state so) { return scuffs[index].strokes.density > 0.0F ? worn_by(so, scuffs[index]) : so; });
    return fold(Steps<material_bloom_kinds>(), scuffed, [&](const uint index, const Surface_state so) { return so >> clouds[index]; });
}

#endif
