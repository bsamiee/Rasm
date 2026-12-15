#pragma once

#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_realtime_event_kind : uint32_t {
    rasm_rhino_realtime_event_kind_start,
    rasm_rhino_realtime_event_kind_resize,
    rasm_rhino_realtime_event_kind_stop,
    rasm_rhino_realtime_event_kind_dynamic_meshes,
    rasm_rhino_realtime_event_kind_dynamic_mesh,
    rasm_rhino_realtime_event_kind_settings,
    rasm_rhino_realtime_event_kind_frame_buffer,
    rasm_rhino_realtime_event_kind_before_objects,
    rasm_rhino_realtime_event_kind_after_objects,
    rasm_rhino_realtime_event_kind_status_bar,
    rasm_rhino_realtime_event_kind_maximum_passes
} rasm_rhino_realtime_event_kind;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_realtime_mode {
    rasm_rhino_uuid id;
    rasm_rhino_text name;
    bool fast_draw;
    bool capture_progress;
    uint8_t reserved[6];
} rasm_rhino_realtime_mode;

typedef struct rasm_rhino_realtime_event {
    void* _Nullable pipeline;
    void* _Nullable window;
    const void* _Nullable view;
    const void* _Nullable viewport;
    const void* _Nullable attributes;
    const void* _Nullable mesh;
    const void* _Nullable material;
    uint32_t document;
    uint32_t instance;
    int32_t width;
    int32_t height;
    int32_t maximum_passes;
    uint32_t component;
    uint32_t click;
    rasm_rhino_realtime_event_kind kind;
} rasm_rhino_realtime_event;

typedef struct rasm_rhino_realtime_callbacks {
    rasm_rhino_status (*on)(void* context, const rasm_rhino_realtime_event* event);
    void (*released)(void* context);
    void* context;
} rasm_rhino_realtime_callbacks;

typedef struct rasm_rhino_realtime_state {
    rasm_rhino_text status;
    double progress;
    int32_t pass;
    int32_t maximum_passes;
    bool started;
    bool completed;
    bool frame_available;
    bool paused;
    bool locked;
    bool post_effects;
    uint8_t reserved[2];
} rasm_rhino_realtime_state;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
