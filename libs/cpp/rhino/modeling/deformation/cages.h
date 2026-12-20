#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/modeling/deformation/morphs.h"
#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rhino_localizer_kind : uint32_t {
    rhino_localizer_kind_control,
    rhino_localizer_kind_sphere,
    rhino_localizer_kind_cylinder,
    rhino_localizer_kind_box,
    rhino_localizer_kind_plane,
    rhino_localizer_kind_convex
} rhino_localizer_kind;

typedef enum rhino_control_kind : uint32_t { rhino_control_kind_unset, rhino_control_kind_curves, rhino_control_kind_surfaces, rhino_control_kind_cage } rhino_control_kind;

// --- [MODELS] --------------------------------------------------------------------------

// --- [CAGES]

typedef struct rhino_cage {
    rhino_xform unit_to_world;
    int32_t order[3];
    int32_t cv_count[3];
    bool rational;
    uint8_t reserved[7];
} rhino_cage;

typedef struct rhino_cage_definition {
    rhino_cage dimensions;
    const double* _Nullable homogeneous_points;
    size_t coordinate_count;
    const double* _Nullable knots;
    size_t knot_count;
    const uint8_t* _Nullable localizers;
    size_t localizer_size;
} rhino_cage_definition;

// --- [CONTROLS]

typedef struct rhino_control_pair {
    const void* origin;
    const void* target;
} rhino_control_pair;

typedef union rhino_control_geometry {
    rhino_cage_definition cage;
    rhino_control_pair pair;
} rhino_control_geometry;

typedef struct rhino_control_definition {
    rhino_control_kind kind;
    uint32_t reserved;
    rhino_control_geometry geometry;
} rhino_control_definition;

typedef union rhino_control_reference {
    rhino_interval curve_domain;
    rhino_interval surface_domains[2];
    rhino_xform world_to_parameter;
} rhino_control_reference;

typedef struct rhino_control_state {
    rhino_control_kind kind;
    int32_t archive_version;
    uint32_t archive_opennurbs;
    uint32_t reserved;
    rhino_morph_settings settings;
    rhino_control_reference reference;
} rhino_control_state;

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

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CAGES]

[[gnu::nothrow]] rhino_status rhino_cage_create(const rhino_cage_definition* definition, void* _Nullable* _Nonnull cage);

[[gnu::nothrow]] void rhino_cage_destroy(void* _Nullable cage);

[[gnu::nothrow]] rhino_status rhino_cage_read(const void* geometry, rhino_cage* cage, void* homogeneous_points, void* knots, void* _Nullable localizers);

[[gnu::nothrow]] rhino_status rhino_cage_localizers_read(const void* geometry, rhino_rows localizers, void* _Nullable retained);

[[gnu::nothrow]] rhino_status rhino_cage_refine(const rhino_cage_definition* definition, int32_t direction, double knot, int32_t multiplicity, rhino_cage* cage, void* homogeneous_points, void* knots);

[[gnu::nothrow]] rhino_status rhino_cage_section_create(const rhino_cage_definition* definition, int32_t direction, double parameter, void* _Nullable* _Nonnull surface);

// --- [CONTROLS]

[[gnu::nothrow]] rhino_status rhino_morph_control_create(const rhino_control_definition* definition, const rhino_localizer* _Nullable localizers, size_t count, void* _Nullable* _Nonnull control);

[[gnu::nothrow]] rhino_status rhino_morph_control_create_with_state(const rhino_control_definition* definition,
    const rhino_control_state* _Nullable state,
    const rhino_archive* _Nullable retained,
    const rhino_localizer* _Nullable localizers,
    size_t count,
    void* _Nullable* _Nonnull control);

[[gnu::nothrow]] rhino_status rhino_morph_control_read(const void* control, rhino_control_state* state, void* _Nullable guides, void* _Nullable retained);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
