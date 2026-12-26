#pragma once

#include <stdint.h>

#include "rhino/render/windows.h"
#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/identities.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((flag_enum)) rhino_realtime_hud_flags : uint32_t {
    rhino_realtime_hud_flags_none = 0U,
    rhino_realtime_hud_flags_shown = 1U << 0U,
    rhino_realtime_hud_flags_controls = 1U << 1U,
    rhino_realtime_hud_flags_passes = 1U << 2U,
    rhino_realtime_hud_flags_maximum_passes = 1U << 3U,
    rhino_realtime_hud_flags_maximum_passes_edit = 1U << 4U,
    rhino_realtime_hud_flags_status_text = 1U << 5U,
    rhino_realtime_hud_flags_post_effects = 1U << 6U
} rhino_realtime_hud_flags;

typedef struct rhino_realtime_mode {
    rhino_uuid id;
    rhino_text name;
    rhino_realtime_hud_flags hud;
    bool fast_draw;
    bool capture_progress;
    uint8_t reserved[2];
} rhino_realtime_mode;

typedef enum rhino_realtime_event_kind : uint32_t {
    rhino_realtime_event_kind_start,
    rhino_realtime_event_kind_resize,
    rhino_realtime_event_kind_stop,
    rhino_realtime_event_kind_dynamic_meshes,
    rhino_realtime_event_kind_dynamic_mesh,
    rhino_realtime_event_kind_settings,
    rhino_realtime_event_kind_frame_buffer,
    rhino_realtime_event_kind_before_objects,
    rhino_realtime_event_kind_after_objects,
    rhino_realtime_event_kind_status_bar,
    rhino_realtime_event_kind_maximum_passes,
    rhino_realtime_event_kind_paused,
    rhino_realtime_event_kind_locked,
    rhino_realtime_event_kind_post_effects
} rhino_realtime_event_kind;

typedef enum rhino_realtime_status_bar_component : uint32_t {
    rhino_realtime_status_bar_component_all,
    rhino_realtime_status_bar_component_play,
    rhino_realtime_status_bar_component_pause,
    rhino_realtime_status_bar_component_stop,
    rhino_realtime_status_bar_component_lock,
    rhino_realtime_status_bar_component_unlock,
    rhino_realtime_status_bar_component_product_name,
    rhino_realtime_status_bar_component_status_text,
    rhino_realtime_status_bar_component_time,
    rhino_realtime_status_bar_component_pass_amount,
    rhino_realtime_status_bar_component_post_effects_on,
    rhino_realtime_status_bar_component_post_effects_off
} rhino_realtime_status_bar_component;

typedef enum rhino_realtime_mouse_click : uint32_t { rhino_realtime_mouse_click_left, rhino_realtime_mouse_click_right, rhino_realtime_mouse_click_double } rhino_realtime_mouse_click;

typedef struct rhino_realtime_event {
    void* _Nullable pipeline;
    const void* _Nullable view;
    const void* _Nullable viewport;
    const void* _Nullable mesh;
    const void* _Nullable material;
    rhino_uuid session;
    rhino_uuid mode;
    uint32_t document;
    uint32_t instance;
    int32_t width;
    int32_t height;
    int32_t maximum_passes;
    rhino_realtime_status_bar_component component;
    rhino_realtime_mouse_click click;
    rhino_realtime_event_kind kind;
    bool enabled;
    bool for_capture;
    uint8_t reserved[6];
} rhino_realtime_event;

typedef struct rhino_realtime_callbacks {
    rhino_status (*on)(void* context, const rhino_realtime_event* event);
    void (*released)(void* context);
    void* context;
} rhino_realtime_callbacks;

typedef struct rhino_realtime_state {
    rhino_text status;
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
} rhino_realtime_state;

typedef struct rhino_realtime_camera {
    void* view;
    void* _Nullable viewport;
    double blur_distance;
    double blur_aperture;
    double blur_jitter;
    uint32_t blur_samples;
    rhino_focal_blur blur;
} rhino_realtime_camera;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_realtime_mode_register(rhino_session* session, const rhino_realtime_mode* mode, rhino_realtime_callbacks callbacks, rhino_handle* handle);

[[gnu::nothrow]] rhino_status rhino_realtime_state_set(rhino_session* session, rhino_handle mode, uint32_t instance, const rhino_realtime_state* state);

[[gnu::nothrow]] rhino_status rhino_realtime_camera_read(const void* view, const void* _Nullable viewport, rhino_realtime_camera* camera);

[[gnu::nothrow]] rhino_status rhino_realtime_mesh_read(const void* mesh, void* copy);

[[gnu::nothrow]] rhino_status rhino_realtime_material_read(const void* material, rhino_rows archive);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
