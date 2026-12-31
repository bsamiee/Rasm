#include "graphics/materials/forming.h"

#include "embedded_fibers.h"
#include "marks.h"
#include "matrix.h"
#include "packing.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_embedded_fibers);
MATERIAL_STAGE(material_marks);
MATERIAL_STAGE(material_matrix);
MATERIAL_STAGE(material_mix);
MATERIAL_STAGE(material_spots);
