#pragma once

#include <stddef.h>
#include <stdint.h>

#include "morphs.h"
#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/geometry.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [LATTICES]

typedef struct rhino_cage {
    rhino_xform world_to_parameter;
    int32_t order[3];
    int32_t cv_count[3];
} rhino_cage;

typedef struct rhino_cage_definition {
    rhino_cage cage;
    const double* _Nullable homogeneous_points;
    size_t coordinate_count;
    const double* _Nullable knots;
    size_t knot_count;
} rhino_cage_definition;

// --- [LOCALIZERS]

typedef enum rhino_localizer_kind : uint32_t {
    rhino_localizer_kind_control,
    rhino_localizer_kind_sphere,
    rhino_localizer_kind_cylinder,
    rhino_localizer_kind_box,
    rhino_localizer_kind_plane,
    rhino_localizer_kind_convex
} rhino_localizer_kind;

typedef struct rhino_convex_region {
    const rhino_plane* _Nullable planes;
    size_t count;
} rhino_convex_region;

typedef union rhino_localizer_shape {
    rhino_point center;
    rhino_line axis;
    rhino_bounding_box box;
    rhino_plane plane;
    rhino_convex_region convex;
} rhino_localizer_shape;

typedef struct rhino_localizer {
    rhino_localizer_kind kind;
    uint32_t reserved;
    double support_distance;
    double falloff_distance;
    rhino_localizer_shape shape;
} rhino_localizer;

// --- [CONTROLS]

typedef enum rhino_control_kind : uint32_t { rhino_control_kind_curves = 1, rhino_control_kind_surfaces, rhino_control_kind_cage } rhino_control_kind;

typedef struct rhino_control_pair {
    const void* origin;
    const void* target;
    const rhino_interval* _Nullable domains;
    size_t domain_count;
} rhino_control_pair;

typedef union rhino_control_shape {
    rhino_cage_definition cage;
    rhino_control_pair pair;
} rhino_control_shape;

typedef struct rhino_control_definition {
    rhino_control_kind kind;
    uint32_t reserved;
    rhino_morph_settings settings;
    rhino_control_shape shape;
    const rhino_localizer* _Nullable localizers;
    size_t localizer_count;
    const uint8_t* _Nullable opaque;
    size_t opaque_size;
} rhino_control_definition;

typedef struct rhino_control_state {
    rhino_control_kind kind;
    uint32_t reserved;
    rhino_morph_settings settings;
    rhino_interval domains[2];
    rhino_cage cage;
} rhino_control_state;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_morph_control_create(const rhino_control_definition* definition, void* _Nullable* _Nonnull control);

[[gnu::nothrow]] rhino_status rhino_morph_control_read(const void* geometry, rhino_control_state* state, void* guides, void* homogeneous_points, void* knots, rhino_rows localizers, void* opaque);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
