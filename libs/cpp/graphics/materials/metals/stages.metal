#include "graphics/materials/forming.h"

#include "alloys.h"
#include "corrosion.h"
#include "fabrication.h"
#include "finishes.h"
#include "mail.h"
#include "pattern_welding.h"
#include "solidification.h"

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Stage>
struct Absent_part<Stage, material_corrosion_system> {
    template <auto Part>
    static inline auto clear(thread Stage& own) -> void {
        own.system.*Part = {};
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_alloy);
MATERIAL_STAGE(material_corrosion, &material_corrosion_system::pitting, &material_corrosion_system::shedding, &material_corrosion_system::streaking);
MATERIAL_STAGE(material_glow);
MATERIAL_STAGE(material_grain_structure);
MATERIAL_STAGE(material_mail);
MATERIAL_SPACINGS(material_mail);
MATERIAL_STAGE(material_mesh);
MATERIAL_SPACINGS(material_mesh);
MATERIAL_LOSS(material_metal_finish);
MATERIAL_SPACINGS(material_metal_finish);
MATERIAL_STAGE(material_pattern_weld);
MATERIAL_SPACINGS(material_pattern_weld);
MATERIAL_STAGE(material_pool, &material_pool::crystals, &material_pool::skin);
MATERIAL_STAGE(material_profile);
MATERIAL_SPACINGS(material_profile);
MATERIAL_STAGE(material_protective_paint, &material_protective_paint::leaks, &material_corrosion_system::pitting, &material_corrosion_system::shedding, &material_corrosion_system::streaking);
MATERIAL_STAGE(material_raised_seam);
MATERIAL_SPACINGS(material_raised_seam);
MATERIAL_STAGE(material_tarnish);
