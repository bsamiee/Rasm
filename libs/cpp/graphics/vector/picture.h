#pragma once

#include <stddef.h>
#include <stdint.h>

#include "data/parameters/parameter.h"
#include "graphics/scheduling/queue.h"
#include "graphics/shading/primitives.h"

#include "drawings.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct REFERENCE vector_picture vector_picture;

typedef struct vector_preparation {
    vector_picture* picture;
    const vector_view* COUNTED_BY(view_count) views MEANING("Views to draw together, each at its place in the results");
    size_t view_count;
    uint64_t scratch MEANING("Bytes the tiles with the most nodes may take while they composite, in batches where they need more. 0 for 64 megabytes");
    uint32_t wanted MEANING("Results whose pipelines are compiled now, one bit each in the order of vector_results. 0 for color on a page of light or the first four films on a page of inks");
    uint32_t capacity MEANING("Sets of views to keep, counting the active set. Zero keeps two for alternating between a redraw and a query. The least recently used leaves first");
} vector_preparation;

typedef struct vector_results {
    METAL_OBJECT(MTLTexture) _Nullable color MEANING("Premultiplied light in the encoding of the drawing");
    METAL_OBJECT(MTLTexture) _Nullable inks MEANING("Tints of the first four inks, bare paper and unused channels at 0");
    METAL_OBJECT(MTLTexture) _Nullable later_inks MEANING("Films of the next four");
    METAL_OBJECT(MTLTexture) _Nullable coverage MEANING("Share of each pixel the nodes cover, whatever their opacity");
    METAL_OBJECT(MTLTexture) _Nullable distance MEANING("Pixels to the nearest edge, negative inside, then the unit direction out of the shape, then coverage");
    METAL_OBJECT(MTLTexture) _Nullable multichannel_distance MEANING("Distance in three channels, for a map read larger than it was drawn");
    METAL_OBJECT(MTLTexture)
    _Nullable stroke MEANING("Distance along the path, pixels from the middle with the left negative, half width in pixels, heading in radians, as vector_picture_role_stroke "
                             "says. Distances along a long path need 32-bit floats");
    METAL_OBJECT(MTLTexture) _Nullable identity MEANING("Name of the node on top over most of a pixel, 0 for empty ground, in a format of 32-bit unsigned integers");
} vector_results;

static_assert(sizeof(vector_preparation) == 40U && sizeof(vector_results) == (vector_picture_role_identity + 1U) * sizeof(void*));
static_assert(__builtin_offsetof(vector_results, coverage) == vector_picture_role_coverage * sizeof(void*));

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Copies the drawing and holds on to the images its paints name. The picture outlives the session. One thread at a time uses a picture") scheduling_status
vector_picture_create(graphics_session* session, const vector_drawing* drawing, vector_picture* _Nullable* _Nonnull picture, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Exchanges the drawing. changed receives what looks different, which vector_view_changed cuts a view to, so that alone is drawn again. The views are prepared again unless "
                         "the drawing is the same. A refused drawing leaves the picture as it was") scheduling_status
vector_picture_update(vector_picture* picture, const vector_drawing* drawing, vector_change* _Nullable changed, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Traces and sorts pictures of one session for their views, and waits for all of them at once. A picture is named once, with every view it is to be drawn in, and one "
                         "prepared for retained views selects them again. No image of a paint is read, so an image may be filled later") scheduling_status
vector_picture_prepare(const vector_preparation* _Nullable COUNTED_BY(count) pictures __attribute__((noescape)), size_t count, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Draws the views last prepared, over their backgrounds, into every texture given. All have one size, and shaders can write them. Without commands it waits for the "
                         "picture. With them it records. With a render encoder it takes no results and blends the views over the first color attachment of the open pass, each at its place, with "
                         "no depth test and no background, and the encoder keeps the pipeline, bindings, viewport, depth state and culling of the picture. retained receives one object to release "
                         "once the last buffer has ended, after a failure too, or null for Metal 3 command buffers, which release it themselves") scheduling_status
vector_picture_draw(vector_picture* picture, const vector_results* _Nullable results, scheduling_commands* _Nullable commands, void* _Nullable* _Nullable retained, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Answers which nodes lie at points of a view last prepared. points holds a packed_float2 for each, in pixels of the page as a pointer gives them, and hits receives the rows "
                         "of the query for each, from the "
                         "topmost node down. It waits or records as vector_picture_draw does") scheduling_status
vector_picture_query(vector_picture* picture,
    const vector_query* query,
    METAL_OBJECT(MTLBuffer) points,
    METAL_OBJECT(MTLBuffer) hits,
    scheduling_commands* _Nullable commands,
    void* _Nullable* _Nullable retained,
    void* _Nullable* _Nullable error);

[[gnu::nothrow]] void vector_picture_destroy(vector_picture* _Nullable picture);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
