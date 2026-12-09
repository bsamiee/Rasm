#pragma once

#include <stdint.h>

#include "rhino/runtime/runtime.h"

RASM_RHINO_BEGIN

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_display_material_refs_read(rasm_rhino_object object, void* viewports, void* materials);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_display_material_ref_remove(rasm_rhino_object object);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_dimension_layer_read(uint32_t document, rasm_rhino_uuid* layer);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_dimension_layer_set(uint32_t document, rasm_rhino_uuid layer);

RASM_RHINO_END
