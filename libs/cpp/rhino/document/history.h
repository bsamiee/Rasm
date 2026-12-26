#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"
#include "rhino/values/identities.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rhino_history_value_kind : uint32_t {
    rhino_history_value_kind_geometries,
    rhino_history_value_kind_transforms,
    rhino_history_value_kind_bools,
    rhino_history_value_kind_points,
    rhino_history_value_kind_vectors,
    rhino_history_value_kind_colors,
    rhino_history_value_kind_strings,
    rhino_history_value_kind_poly_edges,
    rhino_history_value_kind_subd_edge_chains,
    rhino_history_value_kind_obj_refs
} rhino_history_value_kind;

typedef struct rhino_curve_proxy {
    rhino_object_component curve;
    uint32_t reserved0;
    rhino_interval real_curve;
    rhino_interval sub_curve;
    rhino_interval proxy;
    rhino_interval segment_edge;
    rhino_interval segment_trim;
    bool reversed;
    uint8_t reserved1[7];
} rhino_curve_proxy;

typedef struct rhino_poly_edge {
    const rhino_curve_proxy* _Nullable segments;
    const double* _Nullable parameters;
    size_t segment_count;
    size_t parameter_count;
    int32_t evaluation_mode;
    uint32_t reserved;
} rhino_poly_edge;

typedef struct rhino_subd_edge_chain {
    rhino_object subd;
    uint32_t reserved;
    const int32_t* _Nullable edges;
    size_t count;
} rhino_subd_edge_chain;

typedef struct rhino_history_relation {
    bool missing_antecedents;
    bool descendant;
    bool antecedent;
    uint8_t reserved;
} rhino_history_relation;

typedef struct rhino_history_record_info {
    rhino_uuid command_id;
    int32_t version;
    uint32_t reserved;
} rhino_history_record_info;

typedef enum rhino_broken_count : uint32_t { rhino_broken_count_kept, rhino_broken_count_zeroed } rhino_broken_count;

typedef enum rhino_history_action : uint32_t { rhino_history_action_command, rhino_history_action_drag } rhino_history_action;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RECORDS]

[[gnu::nothrow]] rhino_status rhino_history_record_find(uint32_t document, rhino_uuid record, int32_t* table_index);

[[gnu::nothrow]] rhino_status rhino_history_values_read(uint32_t document, rhino_uuid record, rhino_history_value_kind kind, int32_t slot, rhino_rows values);

[[gnu::nothrow]] rhino_status rhino_history_values_read_at(uint32_t document, int32_t table_index, rhino_history_value_kind kind, int32_t slot, rhino_rows values);

[[gnu::nothrow]] rhino_status rhino_history_geometries_read(uint32_t document, rhino_uuid record, int32_t slot, rhino_owned_rows rows);

[[gnu::nothrow]] rhino_status rhino_history_geometries_read_at(uint32_t document, int32_t table_index, int32_t slot, rhino_owned_rows rows);

[[gnu::nothrow]] rhino_status rhino_history_values_write(void* record, rhino_history_value_kind kind, int32_t slot, const void* _Nullable values, size_t count);

[[gnu::nothrow]] rhino_status rhino_history_relation_read(rhino_object object, rhino_uuid other, rhino_history_relation* relation);

[[gnu::nothrow]] rhino_status rhino_history_record_info_read(uint32_t document, rhino_uuid record, rhino_history_record_info* info, rhino_rows antecedents, rhino_rows descendants);

[[gnu::nothrow]] rhino_status rhino_history_record_purge(uint32_t document, rhino_uuid record);

// --- [REPLAY]

[[gnu::nothrow]] rhino_status rhino_history_breaks_count(rhino_broken_count disposition, int32_t* count);

[[gnu::nothrow]] rhino_status rhino_history_breaks_report(uint32_t document, rhino_history_action action, rhino_uuid command);

[[gnu::nothrow]] rhino_status rhino_history_replay(uint32_t document);

[[gnu::nothrow]] rhino_status rhino_history_result_update(void* results, int32_t index, const void* geometry, const void* _Nullable attributes);

// --- [RECORDING]

[[gnu::nothrow]] rhino_status rhino_history_hold_add(rhino_session* session, uint32_t document, rhino_handle* handle);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
