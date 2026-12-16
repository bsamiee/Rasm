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

typedef enum rasm_rhino_history_action : uint32_t { rasm_rhino_history_action_command, rasm_rhino_history_action_drag } rasm_rhino_history_action;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_curve_proxy {
    rasm_rhino_object_component curve;
    uint32_t reserved0;
    rasm_rhino_interval real_curve;
    rasm_rhino_interval sub_curve;
    rasm_rhino_interval proxy;
    rasm_rhino_interval segment_edge;
    rasm_rhino_interval segment_trim;
    bool reversed;
    uint8_t reserved1[7];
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
    uint32_t reserved;
    const int32_t* edges;
    size_t count;
} rasm_rhino_subd_edge_chain;

typedef struct rasm_rhino_history_relation {
    bool missing_antecedents;
    bool descendant;
    bool antecedent;
    uint8_t reserved;
} rasm_rhino_history_relation;

typedef struct rasm_rhino_undo_result {
    size_t remaining_bytes;
    int32_t records_removed;
    uint32_t reserved;
} rasm_rhino_undo_result;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_history_values_read(uint32_t document, rasm_rhino_uuid record, rasm_rhino_history_value_kind kind, int32_t slot, rasm_rhino_rows values);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_history_values_write(void* record, rasm_rhino_history_value_kind kind, int32_t slot, const void* _Nullable values, size_t count);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_history_relation_read(rasm_rhino_object object, rasm_rhino_uuid other, rasm_rhino_history_relation* relation);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_history_breaks_count(bool resets, int32_t* count);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_history_breaks_report(uint32_t document, rasm_rhino_history_action action, rasm_rhino_uuid command);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_history_replay(uint32_t document);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_history_result_update(void* results, int32_t index, const void* geometry);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_undo_cull(uint32_t document, uint32_t minimum, size_t budget, rasm_rhino_undo_result* result);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
