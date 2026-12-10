#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/core/runtime.h"

RASM_RHINO_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_localizer_kind : uint32_t {
    rasm_rhino_localizer_kind_control,
    rasm_rhino_localizer_kind_sphere,
    rasm_rhino_localizer_kind_cylinder,
    rasm_rhino_localizer_kind_box,
    rasm_rhino_localizer_kind_plane,
} rasm_rhino_localizer_kind;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_cage {
    rasm_rhino_point box_corners[8];
    int32_t order[3];
    int32_t cv_count[3];
} rasm_rhino_cage;

typedef union rasm_rhino_localizer_shape {
    rasm_rhino_point center;
    rasm_rhino_line axis;
    rasm_rhino_bounding_box box;
    rasm_rhino_plane plane;
} rasm_rhino_localizer_shape;

typedef struct rasm_rhino_localizer {
    rasm_rhino_localizer_kind kind;
    uint32_t reserved;
    double support_distance;
    double falloff_distance;
    rasm_rhino_localizer_shape shape;
} rasm_rhino_localizer;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_cages_cage_set(rasm_rhino_object object, rasm_rhino_cage cage, rasm_rhino_uuid* id);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_cages_cage_read(const void* geometry, rasm_rhino_cage* cage, void* points, void* weights);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_cages_morph_control_create(rasm_rhino_cage cage, const rasm_rhino_localizer* _Nullable localizers, size_t count, void* _Nullable* _Nonnull control);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_cages_captives_capture(rasm_rhino_object object, const void* joining, void* captives, rasm_rhino_uuid* control);

RASM_RHINO_END
