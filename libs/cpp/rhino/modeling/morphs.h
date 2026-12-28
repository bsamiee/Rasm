#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/errors.h"
#include "rhino/geometry.h"
#include "rhino/sdk.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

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

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_morph_create(const rhino_morph_definition* _Nullable parts, size_t count, rhino_morph* _Nullable* _Nonnull morph);

[[gnu::nothrow]] void rhino_morph_destroy(rhino_morph* _Nullable morph);

[[gnu::nothrow]] rhino_status rhino_morph_points_apply(const rhino_morph* morph, rhino_point* _Nullable points, size_t count);

[[gnu::nothrow]] rhino_status rhino_morph_geometry_apply(const rhino_morph* morph, rhino_morph_settings settings, ON_Geometry* geometry);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
