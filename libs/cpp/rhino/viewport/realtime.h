#pragma once

#include <stdint.h>

#include "rhino/render/windows.h"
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
    rasm_rhino_realtime_event_kind_maximum_passes,
    rasm_rhino_realtime_event_kind_paused,
    rasm_rhino_realtime_event_kind_locked,
    rasm_rhino_realtime_event_kind_post_effects
} rasm_rhino_realtime_event_kind;

typedef enum __attribute__((flag_enum)) rasm_rhino_realtime_hud_flags : uint32_t {
    rasm_rhino_realtime_hud_flags_none = 0U,
    rasm_rhino_realtime_hud_flags_shown = 1U << 0U,
    rasm_rhino_realtime_hud_flags_controls = 1U << 1U,
    rasm_rhino_realtime_hud_flags_passes = 1U << 2U,
    rasm_rhino_realtime_hud_flags_maximum_passes = 1U << 3U,
    rasm_rhino_realtime_hud_flags_maximum_passes_edit = 1U << 4U,
    rasm_rhino_realtime_hud_flags_status_text = 1U << 5U,
    rasm_rhino_realtime_hud_flags_post_effects = 1U << 6U
} rasm_rhino_realtime_hud_flags;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_realtime_mode {
    rasm_rhino_uuid id;
    rasm_rhino_text name;
    rasm_rhino_realtime_hud_flags hud;
    bool fast_draw;
    bool capture_progress;
    uint8_t reserved[2];
} rasm_rhino_realtime_mode;

typedef struct rasm_rhino_realtime_event {
    void* _Nullable pipeline;
    const void* _Nullable view;
    const void* _Nullable viewport;
    const void* _Nullable mesh;
    const void* _Nullable material;
    rasm_rhino_uuid session;
    rasm_rhino_uuid mode;
    uint32_t document;
    uint32_t instance;
    int32_t width;
    int32_t height;
    int32_t maximum_passes;
    uint32_t component;
    uint32_t click;
    rasm_rhino_realtime_event_kind kind;
    bool enabled;
    uint8_t reserved[7];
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

typedef struct rasm_rhino_realtime_camera {
    void* view;
    void* _Nullable viewport;
    double blur_distance;
    double blur_aperture;
    double blur_jitter;
    uint32_t blur_samples;
    rasm_rhino_focal_blur blur;
} rasm_rhino_realtime_camera;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_realtime_camera_read(const void* view, const void* _Nullable viewport, rasm_rhino_realtime_camera* camera);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_realtime_mesh_read(const void* mesh, void* copy);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_realtime_material_read(const void* material, rasm_rhino_rows archive);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
