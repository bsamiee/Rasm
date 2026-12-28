#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/geometry.h"
#include "rhino/identities.h"
#include "rhino/sdk.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { rhino_shading_no_slot = 0xFFFFFFFFU };

enum : uint8_t { rhino_shading_unused_lane = 0xFFU };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_texel material_texel;

// --- [SURFACES]

typedef enum __attribute__((flag_enum)) rhino_shading_flags : uint32_t {
    rhino_shading_flags_none = 0U,
    rhino_shading_flags_captures = 1U << 0U,
    rhino_shading_flags_prints = 1U << 1U
} rhino_shading_flags;

typedef struct rhino_shaded_surface {
    rhino_xform object_to_material_meters;
    const rhino_component_index* _Nullable faces;
    size_t face_count;
    const rhino_uuid* _Nullable instances_outermost_first;
    size_t instance_count;
    const ON_TextureMapping* _Nullable texture_mapping;
    rhino_uuid object;
    uint32_t slot;
    bool translucent;
    uint8_t reserved[3];
} rhino_shaded_surface;

typedef struct rhino_shading_environment {
    void* radiance_texture;
    void* filtered_texture;
    float document_to_map_quaternion[4];
    float gain_rgb[3];
    float white_nits;
} rhino_shading_environment;

// --- [VIEWS]

typedef enum rhino_shading_event_kind : uint32_t { rhino_shading_event_kind_changed, rhino_shading_event_kind_finish_before_return, rhino_shading_event_kind_closed } rhino_shading_event_kind;

typedef struct rhino_shading_event {
    rhino_uuid viewport;
    uint64_t generation;
    rhino_shading_event_kind kind;
    uint32_t reserved;
} rhino_shading_event;

typedef struct rhino_shading_callbacks {
    rhino_status (*on)(void* _Nullable context, const rhino_shading_event* event);
    void (*_Nullable released)(void* _Nullable context);
    void* _Nullable context;
} rhino_shading_callbacks;

// --- [LEASES]

typedef struct rhino_shading_lease rhino_shading_lease;

typedef struct rhino_shading_view {
    rhino_uuid viewport;
    uint64_t generation;
    void* metal_device;
    uint32_t pixel_width;
    uint32_t pixel_height;
} rhino_shading_view;

typedef struct rhino_shading_area {
    uint32_t slot;
    uint32_t first_pixel_x;
    uint32_t first_pixel_y;
    uint32_t pixel_width;
    uint32_t pixel_height;
    uint32_t visible_pixels;
    rhino_status status;
} rhino_shading_area;

typedef struct rhino_shading_pixels {
    void* _Nullable place_meters_rgba32float;
    void* _Nullable slot_r32uint;
    void* _Nullable step_meters_per_pixel_rgba16float;
    void* _Nullable frame_rgba16snorm;
    uint32_t first_pixel_x;
    uint32_t first_pixel_y;
    uint32_t pixels_per_texel;
    uint32_t reserved;
} rhino_shading_pixels;

typedef struct rhino_shading_map {
    void* texture;
    uint8_t texel_float_of_lane[4];
    uint32_t reserved;
} rhino_shading_map;

typedef struct rhino_shading_finish {
    const material_texel* mean_texel;
    const rhino_shading_map* _Nullable maps;
    size_t map_count;
    uint32_t slot;
    uint32_t first_pixel_x;
    uint32_t first_pixel_y;
    uint32_t pixels_per_texel;
    bool unlit;
    uint8_t reserved[7];
} rhino_shading_finish;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_shading_register(rhino_session* session, uint32_t document, rhino_shading_flags flags, rhino_shading_callbacks callbacks, rhino_handle* shading);

[[gnu::nothrow]] rhino_status rhino_shading_surfaces_set(rhino_session* session, rhino_handle shading, const rhino_shaded_surface* _Nullable surfaces, size_t count);

[[gnu::nothrow]] rhino_status rhino_shading_environment_set(rhino_session* session, rhino_handle shading, const rhino_shading_environment* _Nullable environment);

[[gnu::nothrow]] rhino_status rhino_shading_lease_open(rhino_session* session, rhino_handle shading, rhino_uuid viewport, rhino_shading_view* view, rhino_shading_lease* _Nullable* _Nonnull lease);

[[gnu::nothrow]] rhino_status rhino_shading_lease_areas(rhino_shading_lease* lease, rhino_rows areas);

[[gnu::nothrow]] rhino_status rhino_shading_lease_read(rhino_shading_lease* lease, const rhino_shading_pixels* pixels);

[[gnu::nothrow]] rhino_status rhino_shading_lease_finish(rhino_shading_lease* lease, const rhino_shading_finish* finishes, size_t count);

[[gnu::nothrow]] void rhino_shading_lease_close(rhino_shading_lease* _Nullable lease);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
