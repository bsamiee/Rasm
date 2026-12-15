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

typedef enum rasm_rhino_tangent_direction : uint32_t {
    rasm_rhino_tangent_direction_automatic,
    rasm_rhino_tangent_direction_isocurve,
    rasm_rhino_tangent_direction_perpendicular
} rasm_rhino_tangent_direction;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_edge_link {
    int32_t trim;
    bool reversed;
    uint8_t reserved[3];
} rasm_rhino_edge_link;

typedef struct rasm_rhino_edge_tangents {
    rasm_rhino_point point;
    rasm_rhino_vector tangent;
    rasm_rhino_vector binormal;
    rasm_rhino_vector isocurve;
    rasm_rhino_vector surface_tangent;
    rasm_rhino_vector normal;
    rasm_rhino_vector normal_curvature;
    rasm_rhino_vector du;
    rasm_rhino_vector dv;
    rasm_rhino_vector duu;
    rasm_rhino_vector duv;
    rasm_rhino_vector dvv;
    rasm_rhino_vector2d uv;
    int32_t face;
    int32_t edge;
} rasm_rhino_edge_tangents;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_edge_chain_read(
    const void* brep, const rasm_rhino_edge_link* chain, size_t count, double normalized, rasm_rhino_tangent_direction direction, rasm_rhino_edge_tangents* tangents);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
