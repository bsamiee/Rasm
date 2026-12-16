#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_morph_kind : uint32_t {
    rasm_rhino_morph_kind_bend,
    rasm_rhino_morph_kind_flow,
    rasm_rhino_morph_kind_control,
    rasm_rhino_morph_kind_lattice,
    rasm_rhino_morph_kind_sequence,
    rasm_rhino_morph_kind_twist,
    rasm_rhino_morph_kind_stretch,
    rasm_rhino_morph_kind_mesh_cage
} rasm_rhino_morph_kind;

typedef enum rasm_rhino_stretch_reach_kind : uint32_t { rasm_rhino_stretch_reach_kind_point, rasm_rhino_stretch_reach_kind_length } rasm_rhino_stretch_reach_kind;

typedef enum rasm_rhino_morph_subject_kind : uint32_t {
    rasm_rhino_morph_subject_kind_points,
    rasm_rhino_morph_subject_kind_planes,
    rasm_rhino_morph_subject_kind_geometries
} rasm_rhino_morph_subject_kind;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_morph_bend {
    rasm_rhino_line spine;
    rasm_rhino_point through;
    double angle_degrees;
    bool straight;
    bool symmetric;
    bool non_attenuated;
    uint8_t reserved[5];
} rasm_rhino_morph_bend;

typedef struct rasm_rhino_morph_flow {
    const void* origin;
    const void* target;
    const void* _Nullable surface;
    rasm_rhino_interval radii;
    rasm_rhino_vector origin_up;
    rasm_rhino_vector target_up;
    bool reverse_origin;
    bool reverse_target;
    bool prevent_stretching;
    uint8_t reserved[5];
} rasm_rhino_morph_flow;

typedef struct rasm_rhino_morph_sequence {
    const void* _Nullable const* _Nullable morphs;
    size_t count;
} rasm_rhino_morph_sequence;

typedef struct rasm_rhino_morph_lattice {
    rasm_rhino_xform world_to_unit;
    int32_t cv_count[3];
    uint32_t count;
    const rasm_rhino_point* _Nullable points;
} rasm_rhino_morph_lattice;

typedef struct rasm_rhino_morph_twist {
    rasm_rhino_line axis;
    double angle;
    bool infinite;
    uint8_t reserved[7];
} rasm_rhino_morph_twist;

typedef union rasm_rhino_stretch_reach {
    rasm_rhino_point point;
    double length;
} rasm_rhino_stretch_reach;

typedef struct rasm_rhino_morph_stretch {
    rasm_rhino_line axis;
    rasm_rhino_stretch_reach_kind kind;
    uint32_t reserved;
    rasm_rhino_stretch_reach reach;
} rasm_rhino_morph_stretch;

typedef struct rasm_rhino_morph_mesh_cage {
    const void* reference;
    const void* target;
} rasm_rhino_morph_mesh_cage;

typedef union rasm_rhino_morph_source {
    rasm_rhino_morph_bend bend;
    rasm_rhino_morph_flow flow;
    const void* control;
    rasm_rhino_morph_lattice lattice;
    rasm_rhino_morph_sequence sequence;
    rasm_rhino_morph_twist twist;
    rasm_rhino_morph_stretch stretch;
    rasm_rhino_morph_mesh_cage mesh_cage;
} rasm_rhino_morph_source;

typedef struct rasm_rhino_morph_definition {
    rasm_rhino_morph_kind kind;
    uint32_t reserved;
    rasm_rhino_morph_source source;
} rasm_rhino_morph_definition;

typedef struct rasm_rhino_morph_settings {
    double tolerance;
    bool preserve_structure;
    bool quick_preview;
    uint8_t reserved[6];
} rasm_rhino_morph_settings;

typedef union rasm_rhino_morph_subject_data {
    rasm_rhino_point* points;
    rasm_rhino_plane* planes;
    void* _Nullable const* _Nonnull geometries;
} rasm_rhino_morph_subject_data;

typedef struct rasm_rhino_morph_subjects {
    rasm_rhino_morph_subject_kind kind;
    uint32_t reserved;
    rasm_rhino_morph_subject_data data;
    size_t count;
} rasm_rhino_morph_subjects;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_morph_create(const rasm_rhino_morph_definition* definition, void* _Nullable* _Nonnull morph);

[[gnu::nothrow]] void rasm_rhino_morph_destroy(void* _Nullable morph);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_morph_apply(const void* morph, rasm_rhino_morph_settings settings, const rasm_rhino_morph_subjects* subjects, size_t* _Nullable refused);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
