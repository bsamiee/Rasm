#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/core/runtime.h"

RASM_RHINO_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_morph_kind : uint32_t {
    rasm_rhino_morph_kind_bend,
    rasm_rhino_morph_kind_flow,
    rasm_rhino_morph_kind_control,
    rasm_rhino_morph_kind_lattice,
    rasm_rhino_morph_kind_sequence,
} rasm_rhino_morph_kind;

typedef enum rasm_rhino_object_morph_mode : uint32_t {
    rasm_rhino_object_morph_mode_deform,
    rasm_rhino_object_morph_mode_rigid,
} rasm_rhino_object_morph_mode;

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
    bool reverse_origin;
    bool reverse_target;
    bool prevent_stretching;
    bool stairlike;
    uint32_t reserved;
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

typedef union rasm_rhino_morph_source {
    rasm_rhino_morph_bend bend;
    rasm_rhino_morph_flow flow;
    const void* control;
    rasm_rhino_morph_lattice lattice;
    rasm_rhino_morph_sequence sequence;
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

typedef struct rasm_rhino_object_morph {
    rasm_rhino_morph_settings settings;
    rasm_rhino_object_morph_mode mode;
    bool replace;
    uint8_t reserved[3];
} rasm_rhino_object_morph;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_morph_create(const rasm_rhino_morph_definition* definition, void* _Nullable* _Nonnull morph);

[[gnu::nothrow]] void rasm_rhino_morph_destroy(void* _Nullable morph);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_morph_apply(const void* morph, rasm_rhino_morph_settings settings, void* _Nullable const* _Nullable geometries, size_t count, size_t* refused);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_points_morph(const void* morph, const rasm_rhino_point* _Nullable points, size_t count, rasm_rhino_point* _Nullable morphed);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_planes_morph(
    const void* morph, rasm_rhino_morph_settings settings, const rasm_rhino_plane* _Nullable planes, size_t count, rasm_rhino_plane* _Nullable morphed);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_objects_morph(rasm_rhino_object object, const void* morph, rasm_rhino_object_morph options, rasm_rhino_uuid* id);

RASM_RHINO_END
