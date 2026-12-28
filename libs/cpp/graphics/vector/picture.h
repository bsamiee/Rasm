#pragma once

#include <stddef.h>

#include "drawings.h"
#include "graphics/scheduling/pace.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "paints.h"
#include "paths.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { vector_color_limit = 8U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) vector_status : uint32_t {
    vector_status_done,
    vector_status_failed,
    vector_status_invalid,
    vector_status_unsupported,
    vector_status_missing,
    vector_status_out_of_memory,
    vector_status_stalled MEANING("GPU work may still be using the supplied resources. A queue that refuses new submissions remains unavailable")
} vector_status;

typedef struct vector_error vector_error;

typedef struct vector_library vector_library;

typedef struct vector_picture vector_picture;

typedef struct vector_contours vector_contours;

typedef struct vector_resources vector_resources;

typedef struct vector_shaders {
    const char* _Nullable path;
    const void* _Nullable bytes;
    size_t size;
} vector_shaders;

// --- [DRAWING]

typedef struct vector_subpath {
    uint32_t curve_count MEANING("Curves of this subpath, which follow those of the subpath before it");
    uint32_t closed MEANING("1 where a stroke joins the end to the start. Fills close every subpath");
} vector_subpath;

typedef struct vector_layer {
    metal_packed_float3x2 transform MEANING("Units of the curves to the scene");
    uint32_t first_subpath;
    uint32_t subpath_count;
    uint32_t stroke MEANING("Stroke drawn along the subpaths, vector_none to fill them");
    uint32_t mask MEANING("Earlier layer whose area and opacity this one shows through, itself masked by its own, or vector_none");
    uint32_t over MEANING("Layer painted above this one as part of the same object, as a stroke over its fill, or vector_none");
} vector_layer;

typedef struct vector_ink {
    uint32_t paint MEANING("Paint of the layer, vector_none for a mask of full opacity");
    vector_fill_rule fill_rule;
    uint16_t blend_mode MEANING("Blending_mode_code");
} vector_ink;

typedef struct vector_palette {
    const vector_ink* _Nullable inks MEANING("One for each layer");
    size_t ink_count;
    const vector_paint* _Nullable paints MEANING("The package fills in the image of each");
    size_t paint_count;
    void* _Nullable const* _Nullable images MEANING("MTLTexture of each paint that is an image and null for every other, or null where no paint is one");
    const vector_stop* _Nullable stops;
    size_t stop_count;
    const vector_mesh_point* _Nullable mesh_points;
    size_t mesh_point_count;
} vector_palette;

typedef struct vector_drawing {
    const vector_curve* _Nullable curves MEANING("Cubic curves, not rational. Conics and rational curves are approximated by cubics first");
    size_t curve_count;
    const vector_subpath* _Nullable subpaths MEANING("Together they take every curve once, in order. Layers may share them");
    size_t subpath_count;
    const vector_stroke* _Nullable strokes;
    size_t stroke_count;
    const float* _Nullable dashes;
    size_t dash_count;
    const vector_width* _Nullable widths;
    size_t width_count;
    const vector_layer* _Nullable layers MEANING("From the lowest to the topmost. One that another names as mask or over is not drawn by itself");
    size_t layer_count;
    vector_palette palette;
} vector_drawing;

// --- [VIEWS]

typedef struct vector_viewport {
    metal_packed_float3x3 transform MEANING("Scene to pixels, perspective included, with the origin at the top left");
    packed_float4 background MEANING("Straight color in the encoding, under the picture where it is drawn into a texture");
    uint32_t width;
    uint32_t height;
    float tolerance PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Pixels an outline may leave its curve by. 0 takes the finest step the package holds") USUAL(0x1p-11F, 0x1p-4F);
    float dither PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Amplitude of the noise in a gradient. One step of the target's format hides its steps");
    metal_display_encoding encoding MEANING("Color space of every color of the palette and of the target");
} vector_viewport;

typedef struct vector_attachments {
    uint32_t color_formats MEANING("MTLPixelFormat of each color attachment, 0 where there is none. The picture is drawn into the first and leaves the others")[vector_color_limit];
    uint32_t depth_format MEANING("MTLPixelFormat, 0 for none");
    uint32_t stencil_format MEANING("MTLPixelFormat, 0 for none");
    uint32_t sample_count;
} vector_attachments;

typedef struct vector_encoder {
    void* encoder MEANING("MTLRenderCommandEncoder, MTLComputeCommandEncoder or their Metal 4 equivalents");
    void* _Nullable command_buffer MEANING("The MTLCommandBuffer of a Metal 3 encoder; Metal 4 encoders supply their own");
    vector_resources* _Nullable* _Nullable resources MEANING("For Metal 4, receives the resources to retain until the frame completes");
} vector_encoder;

// --- [CONTOURS]

typedef struct vector_field {
    void* texture MEANING("MTLTexture holding the field");
    const float* _Nullable levels MEANING("In ascending order, at most vector_level_limit");
    size_t level_count;
    metal_packed_float3x2 frame MEANING("Pixels of the field to units of the contours");
    packed_float4 channels MEANING("Weight of each channel in the value contoured");
    float smoothness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Straight segments at 0, curves along the field's own level at 1");
} vector_field;

typedef struct vector_lines {
    const vector_curve* curves MEANING("Joined end to end, higher values on the right in pixels of the field");
    size_t curve_count;
    const vector_subpath* subpaths;
    const uint32_t* levels MEANING("Level of each subpath");
    size_t subpath_count;
} vector_lines;

static_assert(sizeof(vector_subpath) == 8U && alignof(vector_subpath) == 4U);
static_assert(sizeof(vector_layer) == 44U && alignof(vector_layer) == 4U);
static_assert(sizeof(vector_ink) == 8U && alignof(vector_ink) == 4U);
static_assert(sizeof(vector_viewport) == 72U && alignof(vector_viewport) == 4U);
static_assert(sizeof(vector_attachments) == 44U && alignof(vector_attachments) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] uint64_t vector_interface_digest();

[[gnu::nothrow]] const char* vector_error_message_read(const vector_error* _Nullable error);

[[gnu::nothrow]] void vector_error_destroy(const vector_error* _Nullable error);

// --- [LIBRARY]

[[gnu::nothrow]] MEANING(
    "Opens the shader library built from the headers of this package. archives names a folder of compiled pipelines the package owns, null to compile them each time") vector_status
    vector_library_open(uint64_t interface_digest,
        void* device,
        const vector_shaders* shaders,
        const char* _Nullable archives,
        scheduling_pace pace,
        vector_library* _Nullable* _Nonnull library,
        const vector_error* _Nullable* _Nullable error);

[[gnu::nothrow]] void vector_library_destroy(vector_library* _Nullable library);

// --- [PICTURE]

[[gnu::nothrow]] MEANING("Copies the drawing. Lengths, bounds and storage follow from it. One thread at a time uses a picture") vector_status
    vector_picture_create(vector_library* library, const vector_drawing* drawing, vector_picture* _Nullable* _Nonnull picture, const vector_error* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Exchanges paints, fill rules and blending, and keeps the traced outlines") vector_status
    vector_picture_paint(vector_picture* picture, const vector_palette* palette, const vector_error* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Draws the finished picture over the background and waits for it. target is an MTLTexture of any color format shaders write or passes draw into, which no other queue uses "
                         "meanwhile. One without shader writes is drawn, which is the faster route") vector_status
    vector_picture_draw(vector_picture* picture, const vector_viewport* viewport, void* target, const vector_error* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Traces and sorts the picture for a view. A retaining MTLCommandBuffer with no open encoder can record the remaining work after counting. An encoder on that buffer or on a "
                         "later buffer of the same queue can consume pending work. Passing null finishes preparation before returning") vector_status
    vector_picture_prepare(vector_picture* picture, const vector_viewport* viewport, void* _Nullable command_buffer, const vector_error* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Blends the view last prepared over the first color attachment of an open MTLRenderCommandEncoder or MTL4RenderCommandEncoder, from its top left corner and at any depth. "
                         "Leaves the encoder with its own pipeline, bindings, viewport, depth state and culling") vector_status
    vector_picture_resolve(vector_picture* picture, const vector_attachments* attachments, const vector_encoder* encoder, const vector_error* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Writes the view last prepared over its background into an MTLTexture, through an open MTLComputeCommandEncoder or MTL4ComputeCommandEncoder") vector_status
    vector_picture_write(vector_picture* picture, void* target, const vector_encoder* encoder, const vector_error* _Nullable* _Nullable error);

[[gnu::nothrow]] void vector_resources_destroy(vector_resources* _Nullable resources);

[[gnu::nothrow]] void vector_picture_destroy(vector_picture* _Nullable picture);

// --- [DISTANCE]

[[gnu::nothrow]] MEANING("Writes the signed distance in pixels to the outline of one layer, negative inside, the offset to its nearest point and the coverage, and waits for them. Distances end at "
                         "reach and see the outline within the view. target is an MTLTexture of four float channels that shaders write") vector_status
    vector_distance_draw(vector_picture* picture, const vector_viewport* viewport, uint32_t layer, float reach, void* target, const vector_error* _Nullable* _Nullable error);

// --- [CONTOURS]

[[gnu::nothrow]] MEANING("Traces the levels of a field as curves a drawing takes, and waits for them") vector_status
    vector_contours_trace(vector_library* library, const vector_field* field, vector_contours* _Nullable* _Nonnull contours, const vector_error* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Holds until the contours are destroyed") vector_lines vector_contours_read(const vector_contours* contours);

[[gnu::nothrow]] void vector_contours_destroy(vector_contours* _Nullable contours);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
