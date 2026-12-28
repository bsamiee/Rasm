#pragma once

#include <stddef.h>

#include "graphics/scheduling/pace.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/fiber.h"
#include "lighting.h"
#include "materials.h"
#include "texel.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_studio material_studio;

typedef struct material_scene material_scene;

typedef struct material_light_textures {
    void* _Nullable picture MEANING("Emission across the face");
    void* _Nullable profile MEANING("Intensity over the angle off the axis and the turn about it, 1 at its largest");
    void* _Nullable mask MEANING("Light a gobo lets pass");
} material_light_textures;

typedef struct material_lighting {
    const metal_light* _Nullable lights MEANING("Lights with positions in units of size, their textures taken from the list below");
    const material_light_textures* _Nullable textures MEANING("Textures of each light with every level, or null where no light has one");
    size_t light_count;
    void* _Nullable panorama MEANING("Equirectangular map of the surroundings in linear light, with every level so small lamps in it stay whole. Null for the backdrop");
    metal_studio backdrop MEANING("Surroundings without a panorama");
    metal_packed_quaternion turn MEANING("Rotation from the scene to the panorama, all 0 for none");
    packed_float3 gain MEANING("Factor on the radiance of the surroundings");
    float size PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Meters one unit of a light's position and size spans");
    uint32_t side MEANING("Texels along each edge of the sampled map, a power of 2");
    uint32_t filtered_side MEANING("Texels along each edge of its sharpest filtered level, a power of 2 of at least 32");
} material_lighting;

typedef struct material_maps {
    material_texel uniform_texel MEANING("Rows every texel shares");
    void* _Nullable rows MEANING("Array texture of baked rows, null for a uniform surface");
    uint64_t row_mask MEANING("Bit of every row the array holds, as in material_bake");
    packed_float2 extent PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Size of the surface the maps cover");
    material_program* _Nullable program MEANING("Material the scene bakes over the extent, in place of given rows");
    packed_float2 corner PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Where on the material's endless surface that bake starts");
    uint32_t texels MEANING("Texels of that bake along the longer side");
} material_maps;

typedef struct material_strand_set {
    material_maps maps;
    void* points MEANING("Buffer of material_strand_point, Catmull-Rom control points");
    size_t point_count;
    void* segments MEANING("Buffer of the first control point of each segment, as 32-bit indices");
    size_t segment_count;
    metal_fiber fiber MEANING("How light crosses each strand. The maps color it, scales open toward its last control point");
} material_strand_set;

typedef struct material_shape {
    material_maps maps;
    material_relief relief MEANING("Form and place of the surface. The maps state its extent, height and height_slice");
    void* _Nullable positions MEANING("Texture of points in meters with coverage in alpha, for material_form_positions");
} material_shape;

typedef struct material_body {
    const material_shape* _Nullable shapes MEANING("Surfaces of the body, as the two walls of a glass block");
    size_t shape_count;
    const material_strand_set* _Nullable strands MEANING("Fibers, hair or grass standing on the body");
    size_t strand_count;
} material_body;

typedef struct material_sheet_layer {
    material_program* program;
    packed_float3 center MEANING("Where the layer stands beside the middle of the sheet, in meters. A second wall 80 mm behind takes z of -0.08");
    metal_packed_quaternion turn MEANING("Rotation of the layer about its middle, all 0 for none. (0, 1, 0, 0) turns it to face away");
} material_sheet_layer;

typedef struct material_picture {
    void* radiance MEANING("32-bit float texture gathering linear light over passes, coverage in alpha");
    void* _Nullable normals MEANING("Shading normal, null with the 6 below it when no denoiser reads them");
    void* _Nullable diffuse;
    void* _Nullable specular;
    void* _Nullable depths;
    void* _Nullable motions MEANING("Pixels from this frame to the one before");
    void* _Nullable roughness;
    void* _Nullable reflections MEANING("Meters from the surface to what a mirror there would show, so a denoiser can follow a reflection past it");
} material_picture;

typedef enum __attribute__((flag_enum)) material_view_flags : uint32_t {
    material_view_flags_none = 0U,
    material_view_flags_whole = 1U << 0U,
    material_view_flags_grazing = 1U << 1U,
    material_view_flags_macro = 1U << 2U,
    material_view_flags_sphere = 1U << 3U,
    material_view_flags_cube = 1U << 4U,
    material_view_flags_usual = material_view_flags_whole | material_view_flags_grazing | material_view_flags_macro | material_view_flags_sphere
} material_view_flags;

typedef struct material_sheet {
    material_view_flags views;
    float size PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Side of the surface shown whole");
    float close_up PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that side the macro view shows, baked at its own scale") USUAL(0.05F, 0.3F);
    float thickness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth of the body as a share of its side") USUAL(0.01F, 0.2F);
    float rounding PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Radius of a cube's edges as a share of half its side");
    uint32_t texels MEANING("Side of each baked map");
    uint32_t cells MEANING("Cells along each side of the relief");
    material_shot shot MEANING("Samples, bounces and limits of every view, whose cameras the sheet sets");
    scheduling_pace pace;
} material_sheet;

// --- [VALUES] --------------------------------------------------------------------------

// --- [PRESETS]

PRESET metal_light material_lights_photographic[] = {
    {.shape = metal_light_shape_rectangle,
        .center = {-1.5F, 1.0F, 0.75F},
        .across = {-0.0970725F, -0.1456088F, 0.0F},
        .up = {-0.0559299F, 0.0372866F, -0.1615752F},
        .radiance = {161.1F, 161.1F, 161.1F}},
    {.shape = metal_light_shape_rectangle,
        .center = {1.2F, 1.3F, 1.5F},
        .across = {-0.5878428F, 0.5426241F, 0.0F},
        .up = {0.3509128F, 0.3801555F, -0.6101983F},
        .radiance = {1.7407F, 1.7407F, 1.7407F}}
};

PRESET material_lighting material_lighting_photographic = {
    .lights = material_lights_photographic,
    .light_count = sizeof(material_lights_photographic) / sizeof(metal_light),
    .backdrop = metal_studio_photographic,
    .gain = {1.0F, 1.0F, 1.0F},
    .size = 1.0F,
    .side = 512U,
    .filtered_side = 128U
};

PRESET material_shot material_shot_quick = {
    .camera = {.eye = {0.0F, 0.0F, 1.0F}, .forward = {0.0F, 0.0F, -1.0F}, .nearest = 0.01F, .across = {0.5F, 0.0F, 0.0F}, .farthest = 100.0F, .up = {0.0F, 0.5F, 0.0F}},
    .jitter = {NAN, NAN},
    .samples = 48U,
    .bounces = 8U,
    .scatterings = 32U,
    .brightest = 10.0F,
    .white_luminance = 1.0F,
    .exterior_ior = 1.0F
};

PRESET material_sheet material_sheet_quick = {
    .views = material_view_flags_usual, .size = 0.5F, .close_up = 0.18F, .thickness = 0.06F, .rounding = 0.1F, .texels = 1024U, .cells = 1024U, .shot = material_shot_quick
};

// --- [OPERATIONS] ----------------------------------------------------------------------

#define MATERIAL_PREVIEW_OPERATIONS(OPERATION) \
    OPERATION(studio_create, \
        material_status, \
        (material_library * library, const material_lighting* _Nullable lighting, material_studio* _Nullable* _Nonnull studio, const material_error* _Nullable* _Nullable error)) \
    OPERATION(studio_environment_read, metal_environment, (const material_studio* studio, void* _Nullable* _Nullable radiance, void* _Nullable* _Nullable filtered)) \
    OPERATION(studio_destroy, void, (material_studio* _Nullable studio)) \
    OPERATION(scene_create, material_status, (material_library * library, const material_body* body, material_scene* _Nullable* _Nonnull scene, const material_error* _Nullable* _Nullable error)) \
    OPERATION(camera_aim, \
        material_camera, \
        (packed_float3 eye, \
            packed_float3 target, \
            float perspective MEANING("1 spreads rays from the eye, 0 keeps them parallel"), \
            float reach MEANING("Half the picture height in meters for parallel rays and at unit distance for spreading ones"), \
            float aspect MEANING("Width over height"))) \
    OPERATION(scene_light, \
        material_status, \
        (material_scene * scene, const material_studio* studio, const material_shot* shot, const material_picture* picture, scheduling_pace pace, const material_error* _Nullable* _Nullable error)) \
    OPERATION(scene_show_supports, bool, (void* device)) \
    OPERATION(scene_show, \
        material_status, \
        (material_scene * scene, \
            const material_studio* studio, \
            const material_shot* shot, \
            void* output MEANING("Private texture receiving linear denoised light. Each destination keeps its own history while its frames count up by one, through moves of the camera and the " \
                                 "lights. Any other frame starts it anew"), \
            float scale MEANING("Side of the traced picture over the side of the output"), \
            scheduling_pace pace, \
            const material_error* _Nullable* _Nullable error)) \
    OPERATION(maps_show, \
        material_status, \
        (material_library * library, \
            const material_maps* maps MEANING("Flat surface centered at 0 facing +z. A supplied program bakes on each call"), \
            const material_studio* studio, \
            const material_shot* shot MEANING("Camera, jitter, white and index. No rays are traced"), \
            void* output MEANING("16 or 32-bit float texture receiving linear light, coverage in alpha"), \
            scheduling_pace pace, \
            const material_error* _Nullable* _Nullable error)) \
    OPERATION(scene_destroy, void, (material_scene* _Nullable scene)) \
    OPERATION(sheet_quick_read, material_sheet, ()) \
    OPERATION(sheet_preview, \
        material_status, \
        (const material_sheet_layer* layers, \
            size_t layer_count, \
            const material_sheet* _Nullable sheet, \
            const material_studio* _Nullable studio, \
            void* picture, \
            const material_error* _Nullable* _Nullable error))

MATERIAL_PREVIEW_OPERATIONS(MATERIAL_DECLARATION)

#undef MATERIAL_DECLARATION

// --- [INTERFACE]

#define MATERIAL_OPERATIONS(OPERATION) \
    MATERIAL_LIBRARY_OPERATIONS(OPERATION) \
    MATERIAL_DESIGN_OPERATIONS(OPERATION) \
    MATERIAL_PROGRAM_OPERATIONS(OPERATION) \
    MATERIAL_PREVIEW_OPERATIONS(OPERATION)

#define MATERIAL_MEMBER(name, result, parameters, ...) result(*_Nonnull name) parameters;

typedef struct material_interface {
    MATERIAL_OPERATIONS(MATERIAL_MEMBER)
} material_interface;

#undef MATERIAL_MEMBER

[[gnu::nothrow]] const material_interface* _Nullable material_interface_resolve(uint64_t expected_digest);

typedef __typeof__(&material_interface_resolve) material_interface_resolver;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
