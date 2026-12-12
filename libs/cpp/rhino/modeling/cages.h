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
    rasm_rhino_localizer_kind_convex,
} rasm_rhino_localizer_kind;

typedef enum rasm_rhino_control_kind : uint32_t {
    rasm_rhino_control_kind_cage,
    rasm_rhino_control_kind_curves,
    rasm_rhino_control_kind_surfaces,
} rasm_rhino_control_kind;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_cage {
    rasm_rhino_point box_corners[8];
    int32_t order[3];
    int32_t cv_count[3];
    bool rational;
    uint8_t reserved[7];
} rasm_rhino_cage;

typedef struct rasm_rhino_cage_definition {
    rasm_rhino_cage dimensions;
    const double* _Nullable homogeneous_points;
    size_t coordinate_count;
    const double* _Nullable knots;
    size_t knot_count;
    const uint8_t* _Nullable localizers;
    size_t localizer_size;
} rasm_rhino_cage_definition;

typedef struct rasm_rhino_control_pair {
    const void* origin;
    const void* target;
} rasm_rhino_control_pair;

typedef union rasm_rhino_control_geometry {
    rasm_rhino_cage_definition cage;
    rasm_rhino_control_pair pair;
} rasm_rhino_control_geometry;

typedef struct rasm_rhino_control_definition {
    rasm_rhino_control_kind kind;
    uint32_t reserved;
    rasm_rhino_control_geometry geometry;
} rasm_rhino_control_definition;

typedef struct rasm_rhino_convex_region {
    const rasm_rhino_plane* _Nullable planes;
    size_t count;
} rasm_rhino_convex_region;

typedef union rasm_rhino_localizer_shape {
    rasm_rhino_point center;
    rasm_rhino_line axis;
    rasm_rhino_bounding_box box;
    rasm_rhino_plane plane;
    rasm_rhino_convex_region convex;
} rasm_rhino_localizer_shape;

typedef struct rasm_rhino_localizer {
    rasm_rhino_localizer_kind kind;
    uint32_t reserved;
    double support_distance;
    double falloff_distance;
    rasm_rhino_localizer_shape shape;
} rasm_rhino_localizer;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_cages_cage_set(rasm_rhino_object object, const rasm_rhino_cage_definition* definition, rasm_rhino_uuid* id);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_cages_cage_read(const void* geometry, rasm_rhino_cage* cage, void* homogeneous_points, void* knots, void* _Nullable localizers);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_cages_cage_refine(
    const rasm_rhino_cage_definition* definition, int32_t direction, double knot, int32_t multiplicity, rasm_rhino_cage* cage, void* homogeneous_points, void* knots);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_cages_cage_surface_read(const rasm_rhino_cage_definition* definition, int32_t direction, double parameter, void* _Nullable* _Nonnull surface);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_cages_morph_control_create(
    const rasm_rhino_control_definition* definition, const rasm_rhino_localizer* _Nullable localizers, size_t count, void* _Nullable* _Nonnull control);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_cages_captives_read(rasm_rhino_object object, void* captives, rasm_rhino_uuid* control);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_cages_captives_capture(rasm_rhino_object object, const void* joining, void* captives, rasm_rhino_uuid* control);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_cages_captive_release(rasm_rhino_object object);

RASM_RHINO_END
