#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rhino_morph_kind : uint32_t {
    rhino_morph_kind_bend,
    rhino_morph_kind_flow,
    rhino_morph_kind_control,
    rhino_morph_kind_lattice,
    rhino_morph_kind_sequence,
    rhino_morph_kind_twist,
    rhino_morph_kind_stretch,
    rhino_morph_kind_mesh_cage
} rhino_morph_kind;

typedef enum rhino_stretch_reach_kind : uint32_t { rhino_stretch_reach_kind_point, rhino_stretch_reach_kind_length } rhino_stretch_reach_kind;

typedef enum rhino_morph_subject_kind : uint32_t {
    rhino_morph_subject_kind_points,
    rhino_morph_subject_kind_planes,
    rhino_morph_subject_kind_geometries,
    rhino_morph_subject_kind_vectors
} rhino_morph_subject_kind;

// --- [MODELS] --------------------------------------------------------------------------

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
    const void* origin;
    const void* target;
    const void* _Nullable surface;
    rhino_interval radii;
    rhino_vector origin_up;
    rhino_vector target_up;
    bool reverse_origin;
    bool reverse_target;
    bool prevent_stretching;
    uint8_t reserved[5];
} rhino_morph_flow;

typedef struct rhino_morph_sequence {
    const void* _Nullable const* _Nullable morphs;
    size_t count;
} rhino_morph_sequence;

typedef struct rhino_morph_lattice {
    rhino_xform world_to_unit;
    int32_t cv_count[3];
    uint32_t count;
    const rhino_point* _Nullable points;
} rhino_morph_lattice;

typedef struct rhino_morph_twist {
    rhino_line axis;
    double angle;
    bool infinite;
    uint8_t reserved[7];
} rhino_morph_twist;

typedef union rhino_stretch_reach {
    rhino_point point;
    double length;
} rhino_stretch_reach;

typedef struct rhino_morph_stretch {
    rhino_line axis;
    rhino_stretch_reach_kind kind;
    uint32_t reserved;
    rhino_stretch_reach reach;
} rhino_morph_stretch;

typedef struct rhino_morph_mesh_cage {
    const void* reference;
    const void* target;
} rhino_morph_mesh_cage;

typedef union rhino_morph_source {
    rhino_morph_bend bend;
    rhino_morph_flow flow;
    const void* control;
    rhino_morph_lattice lattice;
    rhino_morph_sequence sequence;
    rhino_morph_twist twist;
    rhino_morph_stretch stretch;
    rhino_morph_mesh_cage mesh_cage;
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

typedef struct rhino_morph_vector {
    rhino_point tail;
    rhino_vector direction;
} rhino_morph_vector;

typedef union rhino_morph_subject_data {
    rhino_point* _Nullable points;
    rhino_plane* _Nullable planes;
    void* _Nullable const* _Nullable geometries;
    rhino_morph_vector* _Nullable vectors;
} rhino_morph_subject_data;

typedef struct rhino_morph_subjects {
    rhino_morph_subject_kind kind;
    uint32_t reserved;
    rhino_morph_subject_data data;
    size_t count;
} rhino_morph_subjects;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_morph_create(const rhino_morph_definition* definition, void* _Nullable* _Nonnull morph);

[[gnu::nothrow]] void rhino_morph_destroy(void* _Nullable morph);

[[gnu::nothrow]] rhino_status rhino_morph_apply(const void* morph, rhino_morph_settings settings, const rhino_morph_subjects* subjects, size_t* _Nullable refused);

[[gnu::nothrow]] rhino_status rhino_morph_apply_copies(
    const void* morph, rhino_morph_settings settings, const void* _Nullable const* _Nullable geometries, size_t count, rhino_owned_rows copies, size_t* _Nullable refused);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
