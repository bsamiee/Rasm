#pragma once

#include <stddef.h>
#include <stdint.h>

#include "graphics/materials/texel.h"
#include "graphics/shading/parameter.h"
#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"
#include "rhino/values/identities.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SURFACES]

typedef enum __attribute__((flag_enum)) rhino_shading_flags : uint32_t {
    rhino_shading_flags_none = 0U,
    rhino_shading_flags_captures = 1U << 0U,
    rhino_shading_flags_prints = 1U << 1U
} rhino_shading_flags;

typedef struct rhino_shaded_surface {
    rhino_xform to_material MEANING("The object's own coordinates, or u, v and w of its mapping, to meters in the material");
    const rhino_component_index* _Nullable faces MEANING("Faces of a polysurface, mesh or SubD, null for all of the object");
    size_t face_count;
    const rhino_uuid* _Nullable instances MEANING("Block instances that lead to the object, outermost first");
    size_t instance_count;
    const void* _Nullable mapping MEANING("ON_TextureMapping that lays the material along the surface");
    rhino_uuid object;
    uint32_t slot;
    bool translucent MEANING("Whether any of its finish lets light through");
    uint8_t reserved[3];
} rhino_shaded_surface;

typedef struct rhino_shading_environment {
    void* radiance MEANING("MTLTexture with the equal-area octahedral map and every level");
    void* filtered MEANING("MTLTexture with the map seen by rougher mirrors on each level and by a diffuse surface on the last");
    float turn[4] MEANING("Rotation from the document to the map");
    float gain[3];
    float white MEANING("Luminance drawn as white, in cd/m²");
} rhino_shading_environment;

// --- [VIEWS]

typedef enum rhino_shading_event_kind : uint32_t { rhino_shading_event_kind_changed, rhino_shading_event_kind_awaited, rhino_shading_event_kind_closed } rhino_shading_event_kind;

typedef struct rhino_shading_event {
    rhino_uuid viewport;
    uint64_t generation;
    rhino_shading_event_kind kind MEANING("Awaited when a capture or print draws what is finished before the call returns");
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
    void* device MEANING("MTLDevice every texture of the lease belongs to");
    uint32_t width MEANING("Pixels");
    uint32_t height;
} rhino_shading_view;

typedef struct rhino_shading_area {
    uint32_t slot;
    uint32_t x;
    uint32_t y;
    uint32_t width;
    uint32_t height;
    uint32_t pixels MEANING("Pixels of the rectangle that show the slot");
    rhino_status status MEANING("Why a surface of the slot is not drawn: declined when hidden, missing without an object or render mesh, mismatched for a face of another kind");
} rhino_shading_area;

typedef struct rhino_shading_pixels {
    void* _Nullable place MEANING("RGBA32Float: meters in the material, and 1 where a surface is seen");
    void* _Nullable slot MEANING("R32Uint: slot, 0xFFFFFFFF where nothing is seen");
    void* _Nullable step MEANING("RGBA16Float: change of the material plane one pixel right, then one down, in meters");
    void* _Nullable frame MEANING("RGBA16Snorm: octahedral normal, angle of the material's right from the basis of that normal over π, and handedness");
    uint32_t x MEANING("Pixel the first texel starts at");
    uint32_t y;
    uint32_t spacing MEANING("Pixels from one texel to the next");
    uint32_t reserved;
} rhino_shading_pixels;

typedef struct rhino_shading_map {
    void* texture MEANING("MTLTexture over the rectangle of the finish");
    uint8_t channels[4] MEANING("Float of material_texel each lane fills, 255 for none");
    uint32_t reserved;
} rhino_shading_map;

typedef struct rhino_shading_finish {
    const material_texel* texel MEANING("Values of the slot, the means of those its maps vary. Pixels no map covers show these");
    const rhino_shading_map* _Nullable maps;
    size_t map_count;
    uint32_t slot;
    uint32_t x MEANING("Pixel the first texel of every map starts at");
    uint32_t y;
    uint32_t spacing MEANING("Pixels from one texel to the next");
    bool finished MEANING("Whether the base color is light already, drawn as it is");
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
