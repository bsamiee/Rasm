#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stddef.h>
#include <stdint.h>

#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/geometry.h"
#include "rhino/identities.h"
#include "rhino/sdk.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { rhino_shading_most_maps = 12 };

enum : uint32_t { rhino_shading_no_slot = 0xFFFFFFFFU };

enum : uint8_t { rhino_shading_unused_lane = 0xFFU };

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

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
    float direction_to_sun[3];
    float sun_on_white_rgb[3];
} rhino_shading_environment;

typedef struct rhino_shading_edit {
    const rhino_shaded_surface* _Nullable surfaces;
    size_t surface_count;
    const rhino_shading_environment* _Nullable environment;
    bool replaces_surfaces;
    bool replaces_environment;
    uint8_t reserved[6];
} rhino_shading_edit;

// --- [VIEWS]

typedef enum rhino_shading_event_kind : uint32_t { rhino_shading_event_kind_changed, rhino_shading_event_kind_show_before_return, rhino_shading_event_kind_closed } rhino_shading_event_kind;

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

// --- [SNAPSHOTS]

typedef struct rhino_shading_snapshot rhino_shading_snapshot;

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
    uint8_t texel_float_of_lane[sizeof(uint32_t)];
    uint32_t reserved;
} rhino_shading_map;

typedef struct rhino_shading_material {
    const material_texel* mean_texel;
    const rhino_shading_map* _Nullable maps;
    size_t map_count;
    uint32_t slot;
    uint32_t first_pixel_x;
    uint32_t first_pixel_y;
    uint32_t pixels_per_texel;
    float least_height;
    float most_height;
    float depth;
    bool unlit;
    uint8_t reserved[3];
} rhino_shading_material;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_shading_register(rhino_session* session, uint32_t document, rhino_shading_flags flags, rhino_shading_callbacks callbacks, rhino_handle* shading);

[[gnu::nothrow]] rhino_status rhino_shading_edit_apply(rhino_session* session, rhino_handle shading, const rhino_shading_edit* edit);

[[gnu::nothrow]] rhino_status rhino_shading_snapshot_open(
    rhino_session* session, rhino_handle shading, rhino_uuid viewport, rhino_shading_view* view, rhino_shading_snapshot* _Nullable* _Nonnull snapshot);

[[gnu::nothrow]] rhino_status rhino_shading_snapshot_read(rhino_shading_snapshot* snapshot, const rhino_shading_pixels* _Nullable pixels, rhino_rows areas);

[[gnu::nothrow]] rhino_status rhino_shading_snapshot_show(rhino_shading_snapshot* snapshot, const rhino_shading_material* materials, size_t count);

[[gnu::nothrow]] void rhino_shading_snapshot_close(rhino_shading_snapshot* _Nullable snapshot);

#pragma clang assume_nonnull end

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif
