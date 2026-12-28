#pragma once

#include <stddef.h>
#include <stdint.h>

#include "drawings.h"
#include "graphics/scheduling/commands.h"
#include "graphics/scheduling/status.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { vector_color_limit = 8U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct vector_picture vector_picture;

typedef struct vector_preparation {
    vector_picture* picture;
    const vector_view* views MEANING("Views to draw together, each at its place in the results");
    size_t view_count;
    uint64_t scratch MEANING("Bytes the tiles with the most nodes may take while they composite, in batches where they need more. 0 for 64 megabytes");
    uint32_t wanted MEANING("Results whose pipelines are compiled now, one bit each in the order of vector_results. 0 for color");
    uint32_t reserved;
} vector_preparation;

typedef struct vector_results {
    METAL_OBJECT(MTLTexture) _Nullable color MEANING("Premultiplied light in the encoding of the drawing");
    METAL_OBJECT(MTLTexture) _Nullable inks MEANING("Films of the first four inks");
    METAL_OBJECT(MTLTexture) _Nullable later_inks MEANING("Films of the next four");
    METAL_OBJECT(MTLTexture) _Nullable coverage MEANING("Share of each pixel the nodes cover, whatever their opacity");
    METAL_OBJECT(MTLTexture) _Nullable distance MEANING("Pixels to the nearest edge, negative inside, then the unit direction out of the shape, then coverage");
    METAL_OBJECT(MTLTexture) _Nullable multichannel_distance MEANING("Distance in three channels, for a map read larger than it was drawn");
    METAL_OBJECT(MTLTexture) _Nullable stroke MEANING("Distance along the path, half width, pressure, side");
    METAL_OBJECT(MTLTexture) _Nullable identity MEANING("Name of the topmost node, in a format of 32-bit unsigned integers");
} vector_results;

typedef struct vector_attachments {
    uint32_t color_formats MEANING("MTLPixelFormat of each color attachment, 0 where there is none. The picture is drawn into the first and leaves the others")[vector_color_limit];
    uint32_t depth_format MEANING("MTLPixelFormat of the depth attachment of a Metal 3 pass, 0 for none");
    uint32_t stencil_format MEANING("MTLPixelFormat of the stencil attachment of a Metal 3 pass, 0 for none");
    uint32_t sample_count MEANING("0 counts as 1");
} vector_attachments;

static_assert(sizeof(vector_preparation) == 40U && sizeof(vector_results) == (vector_picture_role_identity + 1U) * sizeof(void*));
static_assert(__builtin_offsetof(vector_results, coverage) == vector_picture_role_coverage * sizeof(void*));
static_assert(sizeof(vector_attachments) == 44U && alignof(vector_attachments) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Copies the drawing and holds on to the images its paints name. The picture outlives the session. One thread at a time uses a picture") scheduling_status
    vector_picture_create(graphics_session* session, const vector_drawing* drawing, vector_picture* _Nullable* _Nonnull picture, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Exchanges the drawing. changed receives the least and the greatest corner, in the drawing, of what looks different, all 0 where nothing does. The views are prepared "
                         "again unless nothing does. A refused drawing leaves the picture as it was") scheduling_status
    vector_picture_update(vector_picture* picture, const vector_drawing* drawing, packed_float4* _Nullable changed, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Traces and sorts pictures of one session for their views, and waits for all of them at once. A picture is named once, with every view it is to be drawn in, and one "
                         "prepared for the same views takes no time. No image of a paint is read, so an image may be filled later") scheduling_status
    vector_picture_prepare(const vector_preparation* _Nullable pictures, size_t count, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Draws the views last prepared, over their backgrounds, into every texture given. All have one size, and shaders can write them. Without commands it waits for the "
                         "picture. With them it records, and retained receives one object to release once the last buffer has ended, after a failure too, or null for Metal 3 command buffers, "
                         "which release it themselves") scheduling_status
    vector_picture_draw(vector_picture* picture, const vector_results* results, scheduling_commands* _Nullable commands, void* _Nullable* _Nullable retained, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Blends the views last prepared over the first color attachment of an open MTLRenderCommandEncoder or MTL4RenderCommandEncoder, each at its place, with no depth test "
                         "and no background. The encoder keeps the pipeline, bindings, viewport, depth state and culling of the picture. retained receives one object to release once the pass has "
                         "ended. Only a Metal 3 pass whose command buffer retains what it uses goes without") scheduling_status
    vector_picture_blend(vector_picture* picture, const vector_attachments* attachments, METAL_OBJECT(NSObject) encoder, void* _Nullable* _Nullable retained, void* _Nullable* _Nullable error);

[[gnu::nothrow]] void vector_picture_destroy(vector_picture* _Nullable picture);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
