#include "graphics/materials/forming.h"

#include "fired_clay.h"
#include "glazing.h"

// --- [TYPES] ---------------------------------------------------------------------------

template <>
struct Absent_part<material_fired_clay, material_kiln> {
    template <auto Part>
    static inline auto clear(thread material_fired_clay& own) -> void {
        own.kiln.*Part = {};
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_fired_clay,
    &material_fired_clay::figures,
    &material_fired_clay::perforations,
    &material_fired_clay::formings,
    &material_fired_clay::units,
    &material_fired_clay::clays,
    &material_kiln::flames,
    &material_kiln::kissed);
MATERIAL_STAGE(material_ceramic_glazing, &material_ceramic_glazing::decorations, &material_ceramic_glazing::tile, &material_ceramic_glazing::glazes);
MATERIAL_SPACINGS(material_ceramic_glazing);
