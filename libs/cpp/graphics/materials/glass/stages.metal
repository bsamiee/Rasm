#include "decoration.h"
#include "glazing.h"
#include "graphics/materials/forming.h"
#include "ice.h"
#include "impact.h"
#include "photovoltaic.h"
#include "sheet.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [PANES]

MATERIAL_STAGE(material_glass);
MATERIAL_SPACINGS(material_glass);
MATERIAL_STAGE(material_cover_glass);
MATERIAL_STAGE(material_wires);
MATERIAL_SPACINGS(material_wires);
MATERIAL_STAGE(material_fluorescence);
MATERIAL_STAGE(material_temper);
MATERIAL_SPACINGS(material_temper);

// --- [FINISHES]

MATERIAL_STAGE(material_etching);
MATERIAL_STAGE(material_glass_edge);
MATERIAL_STAGE(material_glass_enamel);
MATERIAL_STAGE(material_glass_film);
MATERIAL_SPACINGS(material_glass_screen);
MATERIAL_STAGE(material_silvering);

// --- [GLAZING]

MATERIAL_STAGE(material_came);
MATERIAL_STAGE(material_framing);
MATERIAL_STAGE(material_spacer);

// --- [BREAKAGE]

MATERIAL_STAGE(material_impact);

// --- [ICE]

MATERIAL_STAGE(material_ice_bubbles);
MATERIAL_STAGE(material_ice_candling);
MATERIAL_STAGE(material_ice_tubes);

// --- [SOLAR_MODULES]

MATERIAL_STAGE(material_photovoltaic);
