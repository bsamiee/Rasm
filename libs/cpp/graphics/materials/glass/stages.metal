#include "graphics/materials/forming.h"

#include "finishing.h"
#include "ice.h"
#include "impact.h"
#include "pane.h"
#include "photovoltaic.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [PANES]

MATERIAL_STAGE(material_glass, &material_glass::forming, &material_glass::roller, &material_glass::trails, &material_glass::mold);
MATERIAL_SPACINGS(material_glass);
MATERIAL_STAGE(material_wires);
MATERIAL_SPACINGS(material_wires);
MATERIAL_STAGE(material_fluorescence);
MATERIAL_STAGE(material_temper);
MATERIAL_SPACINGS(material_temper);

// --- [FINISHES]

MATERIAL_STAGE(material_glass_edge);
MATERIAL_STAGE(material_glass_coating, &material_glass_coating::pits, &material_glass_coating::loss, &material_glass_coating::tarnish);

// --- [GLAZING]

MATERIAL_STAGE(material_came);
MATERIAL_STAGE(material_spacer);

// --- [BREAKAGE]

MATERIAL_BREAK(material_impact, &material_impact::hairs);

// --- [ICE]

MATERIAL_STAGE(material_ice_bubbles);
MATERIAL_STAGE(material_ice_candling);
MATERIAL_STAGE(material_ice_tubes);

// --- [SOLAR_MODULES]

MATERIAL_STAGE(material_photovoltaic, &material_photovoltaic::wear);
