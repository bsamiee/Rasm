#pragma once

#include <stdint.h>

#include "comparison.h"
#include "design.h"
#include "library.h"
#include "materials.h"
#include "sampler.h"
#include "scene.h"
#include "search.h"
#include "spacings.h"
#include "unit_lists.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

#define MATERIAL_OPERATIONS(OPERATION) \
    MATERIAL_LIBRARY_OPERATIONS(OPERATION) \
    MATERIAL_DESIGN_OPERATIONS(OPERATION) \
    MATERIAL_SEARCH_OPERATIONS(OPERATION) \
    MATERIAL_PROGRAM_OPERATIONS(OPERATION) \
    MATERIAL_SPACINGS_OPERATIONS(OPERATION) \
    MATERIAL_BAKE_OPERATIONS(OPERATION) \
    MATERIAL_COMPARISON_OPERATIONS(OPERATION) \
    MATERIAL_SAMPLER_OPERATIONS(OPERATION) \
    MATERIAL_UNIT_OPERATIONS(OPERATION) \
    MATERIAL_SCENE_OPERATIONS(OPERATION)

#define MATERIAL_MEMBER(name, result, parameters, ...) result(*_Nonnull name) parameters;

typedef struct material_interface {
    MATERIAL_OPERATIONS(MATERIAL_MEMBER)
} material_interface;

#undef MATERIAL_MEMBER

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] const material_interface* _Nullable material_interface_resolve(uint64_t expected_digest);

typedef __typeof__(&material_interface_resolve) material_interface_resolver;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
