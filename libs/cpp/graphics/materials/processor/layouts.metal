#include "graphics/materials/stage.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/surfaces/location.h"

#include "layouts.hxx"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void material_layouts_read(device material_layouts& layouts [[buffer(0)]]) {
    layouts = material_layouts{.surface = uint(sizeof(Surface_state)), .sample = uint(sizeof(Field_sample)), .location = uint(sizeof(Surface_location))};
}
