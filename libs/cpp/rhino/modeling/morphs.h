#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/geometry.h"
#include "rhino/sdk.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [MORPHS]

typedef struct rhino_morph rhino_morph;

typedef enum rhino_morph_kind : uint32_t { rhino_morph_kind_host, rhino_morph_kind_function, rhino_morph_kind_bend, rhino_morph_kind_flow, rhino_morph_kind_control } rhino_morph_kind;

typedef struct rhino_morph_function {
    void* _Nullable context;
    rhino_point (*place)(void* _Nullable context, rhino_point point);
} rhino_morph_function;

typedef struct rhino_morph_bend {
    rhino_line spine;
    rhino_point through;
    double angle_degrees;
    bool straight;
    bool symmetric;
    bool non_attenuated;
    uint8_t reserved[5];
} rhino_morph_bend;

typedef struct rhino_morph_flow {
    const ON_Geometry* origin;
    const ON_Geometry* target;
    const ON_Geometry* _Nullable surface;
    rhino_interval radii;
    rhino_vector origin_up;
    rhino_vector target_up;
    bool reverse_origin;
    bool reverse_target;
    bool prevent_stretching;
    uint8_t reserved[5];
} rhino_morph_flow;

typedef union rhino_morph_source {
    const ON_SpaceMorph* host;
    rhino_morph_function function;
    rhino_morph_bend bend;
    rhino_morph_flow flow;
    const ON_Geometry* control;
} rhino_morph_source;

typedef struct rhino_morph_definition {
    rhino_morph_kind kind;
    uint32_t reserved;
    rhino_morph_source source;
} rhino_morph_definition;

typedef struct rhino_morph_settings {
    double tolerance;
    bool preserve_structure;
    bool quick_preview;
    uint8_t reserved[6];
} rhino_morph_settings;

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
    const ON_Geometry* origin;
    const ON_Geometry* target;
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

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_morph_create(const rhino_morph_definition* _Nullable parts, size_t count, rhino_morph* _Nullable* _Nonnull morph);

[[gnu::nothrow]] void rhino_morph_destroy(rhino_morph* _Nullable morph);

[[gnu::nothrow]] rhino_status rhino_morph_apply(const rhino_morph* morph, rhino_morph_settings settings, ON_Geometry* _Nullable geometry, rhino_point* _Nullable points, size_t count);

[[gnu::nothrow]] rhino_status rhino_morph_control_create(const rhino_control_definition* definition, ON_Geometry* _Nullable* _Nonnull control);

[[gnu::nothrow]] rhino_status rhino_morph_control_read(const ON_Geometry* geometry, rhino_rows control, rhino_rows guides);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
