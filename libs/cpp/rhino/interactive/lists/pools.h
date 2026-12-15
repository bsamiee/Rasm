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

typedef enum __attribute__((flag_enum)) rasm_rhino_presence_flags : uint32_t {
    rasm_rhino_presence_flags_none = 0U,
    rasm_rhino_presence_flags_hidden = 1U << 0U,
    rasm_rhino_presence_flags_disabled = 1U << 1U,
    rasm_rhino_presence_flags_follows = 1U << 2U,
    rasm_rhino_presence_flags_dark = 1U << 3U
} rasm_rhino_presence_flags;

typedef enum rasm_rhino_display_pool : uint32_t {
    rasm_rhino_display_pool_components,
    rasm_rhino_display_pool_values,
    rasm_rhino_display_pool_operations,
    rasm_rhino_display_pool_scalars,
    rasm_rhino_display_pool_pieces,
    rasm_rhino_display_pool_formats,
    rasm_rhino_display_pool_graduations,
    rasm_rhino_display_pool_stops,
    rasm_rhino_display_pool_gradients,
    rasm_rhino_display_pool_styles,
    rasm_rhino_display_pool_fonts,
    rasm_rhino_display_pool_readout_runs,
    rasm_rhino_display_pool_rails,
    rasm_rhino_display_pool_motions,
    rasm_rhino_display_pool_joins,
    rasm_rhino_display_pool_snap_curves,
    rasm_rhino_display_pool_drags,
    rasm_rhino_display_pool_primitives,
    rasm_rhino_display_pool_parts,
    rasm_rhino_display_pool_objects,
    rasm_rhino_display_pool_texts,
    rasm_rhino_display_pool_characters,
    rasm_rhino_display_pool_geometries
} rasm_rhino_display_pool;

typedef enum rasm_rhino_display_event_kind : uint32_t {
    rasm_rhino_display_event_kind_moved,
    rasm_rhino_display_event_kind_dropped,
    rasm_rhino_display_event_kind_ran,
    rasm_rhino_display_event_kind_canceled,
    rasm_rhino_display_event_kind_transformed,
    rasm_rhino_display_event_kind_removed,
    rasm_rhino_display_event_kind_detached,
    rasm_rhino_display_event_kind_transforming,
    rasm_rhino_display_event_kind_grips_deleted
} rasm_rhino_display_event_kind;

// --- [MODELS] --------------------------------------------------------------------------

#pragma clang diagnostic push
#pragma clang diagnostic error "-Wpadded"

typedef struct rasm_rhino_span {
    const void* _Nullable data;
    size_t count;
} rasm_rhino_span;

typedef struct rasm_rhino_display_list {
    rasm_rhino_span pools[rasm_rhino_display_pool_geometries + 1];
    double scale;
    rasm_rhino_range singular;
    rasm_rhino_range plural;
    rasm_rhino_range frame;
    rasm_rhino_presence_flags presence;
    uint32_t alternate;
} rasm_rhino_display_list;

typedef struct rasm_rhino_display_event {
    const double* _Nullable values;
    rasm_rhino_text text;
    void* _Nullable* _Nullable replacement;
    size_t value_count;
    rasm_rhino_xform xform;
    rasm_rhino_point point;
    rasm_rhino_object object;
    rasm_rhino_component_index component;
    uint32_t edit;
    rasm_rhino_display_event_kind kind;
    uint32_t reserved;
    const uint32_t* _Nullable parts;
    size_t part_count;
} rasm_rhino_display_event;

#pragma clang diagnostic pop

typedef struct rasm_rhino_display_callbacks {
    rasm_rhino_status (*on)(void* context, const rasm_rhino_display_event* event);
    void (*released)(void* context);
    void* context;
} rasm_rhino_display_callbacks;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
