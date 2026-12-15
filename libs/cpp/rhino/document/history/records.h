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

typedef enum rasm_rhino_history_value_kind : uint32_t {
    rasm_rhino_history_value_kind_geometries,
    rasm_rhino_history_value_kind_transforms,
    rasm_rhino_history_value_kind_bools,
    rasm_rhino_history_value_kind_points,
    rasm_rhino_history_value_kind_vectors,
    rasm_rhino_history_value_kind_colors,
    rasm_rhino_history_value_kind_strings,
    rasm_rhino_history_value_kind_poly_edges,
    rasm_rhino_history_value_kind_subd_edge_chains
} rasm_rhino_history_value_kind;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_curve_proxy {
    rasm_rhino_object_component curve;
    rasm_rhino_interval real_curve;
    rasm_rhino_interval sub_curve;
    rasm_rhino_interval proxy;
    rasm_rhino_interval segment_edge;
    rasm_rhino_interval segment_trim;
    bool reversed;
    uint8_t reserved[7];
} rasm_rhino_curve_proxy;

typedef struct rasm_rhino_poly_edge {
    const rasm_rhino_curve_proxy* segments;
    const double* parameters;
    size_t segment_count;
    size_t parameter_count;
    int32_t evaluation_mode;
    uint32_t reserved;
} rasm_rhino_poly_edge;

typedef struct rasm_rhino_subd_edge_chain {
    rasm_rhino_object subd;
    const int32_t* edges;
    size_t count;
} rasm_rhino_subd_edge_chain;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_history_values_read(const void* record, rasm_rhino_history_value_kind kind, int32_t slot, rasm_rhino_rows values);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_history_values_write(void* record, rasm_rhino_history_value_kind kind, int32_t slot, const void* _Nullable values, size_t count);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
