#pragma once

#include <stddef.h>

#include "design.h"
#include "geometry.h"
#include "geometry/meshes/body.h"
#include "graphics/scheduling/pace.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/fiber.h"
#include "materials.h"
#include "texel.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_lighting material_lighting;

typedef struct material_scene material_scene;

typedef struct material_light_rig {
    const metal_light* _Nullable lights MEANING(
        "Lights with positions in units of size. The handles of their picture and profile hold MTLTextures, and masks is the place of their first one in the list below, counted from 0");
    size_t light_count;
    const light_mask* _Nullable masks MEANING("Windows, blinds and leaves the lights shine through, with places in units of size and MTLTextures in the handles of their pictures");
    size_t mask_count;
    const lamp_emitter* _Nullable emitters MEANING("Spectra the lights name by their place in this list, counted from 1");
    size_t emitter_count;
    void* _Nullable panorama MEANING("Equirectangular map of the surroundings in linear light, null for the backdrop");
    metal_studio backdrop MEANING("Surroundings without a panorama");
    metal_packed_quaternion turn MEANING("Rotation from the scene to the panorama, all 0 for none");
    packed_float3 gain MEANING("Factor on the radiance of the surroundings");
    float size PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Meters one unit of a light's position and size spans. 0 fits the rig to the scene it lights, around its middle");
    uint32_t side MEANING("Texels along each edge of the sampled map, a power of 2, 0 for 512");
    uint32_t filtered_side MEANING("Texels along each edge of its sharpest filtered level, a power of 2 of at least 32, 0 for 128");
} material_light_rig;

// --- [SHAPES]

typedef struct material_surface {
    material_texel texel MEANING("Rows an array of baked rows leaves out, or the whole of an even surface");
    material_program* _Nullable program MEANING("Material the scene bakes over the extent, in place of given rows");
    const material_instance* _Nullable instance MEANING("Pictures and fields of this surface alone, null for those of the program");
    void* _Nullable rows MEANING("Array texture of baked rows, null for an even surface");
    const material_environment* _Nullable environment MEANING("Surroundings of the program at the size of its bake, null for what the bake measures by itself");
    uint64_t row_mask MEANING("Bit of every row the array holds, as in material_bake");
    packed_float2 extent PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Size the maps cover before they repeat. 0 for the size of the shape, then the width the program shows itself at");
    packed_float2 corner PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Where on the material's endless surface the bake starts");
    uint32_t texels MEANING("Texels of that bake along its longer side, 0 for 1,024");
    uint32_t identity PARAMETER(parameter_unit_one, 0U, 0xFFFFFFFU, "Number the caller gives this material, which the identity plane shows");
} material_surface;

typedef struct material_shape {
    const material_surface* surfaces MEANING("Material of each slot of a mesh, the last one for any slot past them. Every other form takes the first");
    size_t surface_count;
    material_form form;
    uint32_t cells MEANING("Cells along the longer side of the relief, 0 for one on each texel up to 1,024");
    packed_float2 origin PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Corner of the form on the maps");
    packed_float2 size PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Part of the surface the form shows, running right and down as seen from outside. 0 for the extent of the maps");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Depth of the body behind a plane, 0 for a sheet. Spheres and cubes are full, given positions a sheet") USUAL(0.0F, 0.1F);
    float rounding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Radius of a cube's edges as a share of half its side, 0 for 0.1") USUAL(0.02F, 0.3F);
    packed_float3 center MEANING("Where the middle of a form, or the origin of a mesh, stands in the scene, in meters");
    metal_packed_quaternion turn MEANING("Rotation about that place, all 0 for none");
    void* _Nullable positions MEANING("Texture of points in meters with coverage in alpha, for material_form_positions");
    const mesh_body* _Nullable mesh MEANING(
        "Triangles of material_form_mesh, copied. One unit of its coordinates spans the maps, and a body without them takes the maps from the axis each triangle faces most");
    const material_strand_point* _Nullable points MEANING("Catmull-Rom control points of material_form_strands, copied");
    size_t point_count;
    const uint32_t* _Nullable segments MEANING("First control point of each segment, copied");
    size_t segment_count;
    uint64_t contents MEANING("Number of what the pointers of this shape and its surfaces lead to, programs and instances aside, which are always compared. The same number means the same contents "
                              "wherever they lie, 0 compares the textures and lists by their places");
    metal_fiber fiber MEANING("How light crosses each strand. The maps color it, scales open toward its last control point");
    uint32_t object MEANING("Number the caller gives this object, to which the identity plane adds the part of a mesh");
    uint32_t cut PARAMETER(parameter_unit_one, 0U, 15U, "Cutting plane that opened this surface, counted from 1. 0 for a surface of the model");
} material_shape;

typedef struct material_bounds {
    packed_float3 least;
    packed_float3 most;
} material_bounds;

// --- [SHOTS]

typedef struct material_view {
    packed_float3 toward MEANING("Direction from the middle of the scene to the camera, of any length");
    packed_float3 up MEANING("Direction that points up in the picture, all 0 for +z, or for +y where the camera looks along z");
    float distance PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Radii of the scene from its middle to the camera, which stays outside them. 0 for a picture without perspective") USUAL(1.5F, 10.0F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Part of what frames the whole scene that the picture shows around its middle, 0 for all of it") USUAL(0.05F, 1.0F);
} material_view;

typedef enum __attribute__((enum_extensibility(closed))) material_method : uint32_t {
    material_method_shaded MEANING("First surface alone under filtered light, which casts no shadows. One plane needs no ray tracing"),
    material_method_traced MEANING("Paths gathered over passes, which end at the true light"),
    material_method_denoised MEANING("A few paths rebuilt by MetalFX at the size of the picture")
} material_method;

typedef struct material_shot {
    shading_camera_view view MEANING("Camera, coding of its depth plane and shift. The size of the picture replaces that of the lens");
    material_method method;
    uint32_t centered MEANING("1 to send every ray through the shifted middle of its pixel, as an outside temporal scaler asks. 0 spreads them over the pixel");
    float scale PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Side of the traced picture over the side of a denoised one, 0 for 1. No smaller than the device can enlarge") USUAL(0.33F, 1.0F);
    uint32_t restarts MEANING("1 to forget what the texture holds, as for one whose pixels came from elsewhere");
    uint32_t samples PARAMETER(parameter_unit_one, 1.0F, 65536.0F, "Samples of every pixel this call adds, one for each dispatch");
    uint32_t bounces PARAMETER(parameter_unit_one, 0.0F, material_most_bounces, "Surfaces a path meets after the first") USUAL(2.0F, 16.0F);
    uint32_t scatterings PARAMETER(parameter_unit_one, 1.0F, material_most_scatterings, "Scattering events along a path before diffusion takes over") USUAL(8.0F, 24.0F);
    uint32_t seed;
    float brightest MEANING("Most light one bounced path may add, in W/(m² sr). Infinity removes nothing");
    float white_luminance PARAMETER(parameter_unit_candela_per_square_meter, 0.0F, INFINITY, "Luminance of a radiance of 1") USUAL(1.0F, 1000.0F);
    float exterior_ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Refractive index around the shapes");
} material_shot;

typedef struct material_picture {
    void* radiance MEANING("Linear light with coverage in alpha, in any storage. Traced light gathers in 32-bit float and shaded light in 16 or 32-bit float, both read and written by shaders. A "
                           "denoised picture takes a "
                           "format MetalFX writes");
    void* _Nullable normals MEANING(
        "Shading normal in the scene. This and every plane below is null where nobody reads it. All but the identities show the first surface that is no clear pane, through the middle of each pixel, "
        "and are drawn as the picture starts anew");
    void* _Nullable diffuse MEANING("Share of light the surface scatters, after the panes before it");
    void* _Nullable specular MEANING("Share of light it mirrors straight on, after the panes before it");
    void* _Nullable depths MEANING("Distance along the view in the coding of the shot");
    void* _Nullable motions MEANING("Pixels right and down from this picture to the one before in the same radiance texture. Two lanes more, as in frame_motion_field, hold the share of its history a "
                                    "pixel keeps and the meters the surface stood farther away then");
    void* _Nullable roughness;
    void* _Nullable reflections MEANING(
        "Meters from the surface to what the first surface met mirrors there, so a denoiser can follow a reflection past it. Below 0 where a pane mirrors something nearer than the surface behind it");
    void* _Nullable changes MEANING("1 where the shape seen changed its material or form since the picture before");
    void* _Nullable identities MEANING(
        "Two 32-bit unsigned channels holding the object with its part, the material and the cut of the first surface met, panes too, as viewport_identity_packed lays them out");
} material_picture;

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

PRESET material_light_rig material_light_rig_photographic = {
    .lights = material_lights_photographic, .light_count = sizeof(material_lights_photographic) / sizeof(metal_light), .backdrop = metal_studio_photographic, .gain = {1.0F, 1.0F, 1.0F}
};

PRESET metal_light material_lights_sunlit[] = {{.shape = metal_light_shape_distant, .center = {-0.5F, 0.5F, 0.7071F}, .angular_radius = 0.00465F, .radiance = {40930.0F, 38310.0F, 35070.0F}}};

PRESET material_light_rig material_light_rig_sunlit = {
    .lights = material_lights_sunlit,
    .light_count = sizeof(material_lights_sunlit) / sizeof(metal_light),
    .backdrop = {.sky = {0.183F, 0.225F, 0.276F}, .ground = 0.2F, .horizon_width = 0.1F, .softbox_width = 0.1F},
    .gain = {1.0F, 1.0F, 1.0F}
};

PRESET material_view material_view_face = {.toward = {0.0F, 0.0F, 1.0F}, .share = 1.0F};

PRESET material_view material_view_grazing = {.toward = {-0.27F, -0.75F, 0.6F}, .distance = 2.5F, .share = 1.0F};

PRESET material_view material_view_close = {.toward = {0.0F, 0.0F, 1.0F}, .share = 0.18F};

PRESET material_view material_view_corner = {.toward = {-0.56F, -0.7F, 0.45F}, .distance = 6.0F, .share = 1.0F};

PRESET material_shot material_shot_quick = {.method = material_method_traced, .samples = 48U, .bounces = 8U, .scatterings = 32U, .brightest = 10.0F, .white_luminance = 1.0F, .exterior_ior = 1.0F};

// --- [OPERATIONS] ----------------------------------------------------------------------

#define MATERIAL_SCENE_OPERATIONS(OPERATION) \
    OPERATION(method_supports, bool, (const material_library* library, material_method method), MEANING("Whether this device draws any shape by a method. One shaded plane is drawn on all of them")) \
    OPERATION(lighting_create, \
        material_status, \
        (material_library * library, const material_light_rig* _Nullable rig, material_lighting* _Nullable* _Nonnull lighting, const material_error* _Nullable* _Nullable error), \
        MEANING("Null lights as a photographer does, at the size of the scene. The lighting retains its textures and makes the levels of any that has one alone. A refusal names its place, as " \
                "lights[2].masks")) \
    OPERATION(lighting_edit, \
        material_status, \
        (material_lighting * lighting, const material_light_rig* _Nullable rig, const material_error* _Nullable* _Nullable error), \
        MEANING("Takes the rig as it is now. The map of the surroundings stays while the panorama, the backdrop and both sides do, and so do the levels of every texture it holds, so a moved lamp " \
                "costs nothing on the GPU. A picture under way keeps the rig it began with, and a failure leaves the lighting as it was")) \
    OPERATION(lighting_rig_read, \
        material_light_rig, \
        (const material_lighting* _Nullable lighting), \
        MEANING("Rig a lighting stands at, whose lists live until its next edit. Null gives the photographic one")) \
    OPERATION(lighting_environment_read, \
        metal_environment, \
        (const material_lighting* lighting, void* _Nullable* _Nullable radiance, void* _Nullable* _Nullable filtered), \
        MEANING("Maps of the surroundings, which live until an edit replaces them")) \
    OPERATION(lighting_destroy, void, (material_lighting* _Nullable lighting)) \
    OPERATION(scene_create, \
        material_status, \
        (material_library * library, \
            const material_shape* shapes, \
            size_t count, \
            const uint32_t* _Nullable cancelled MEANING("Another thread sets it to 1 to stop the call after the command in flight"), \
            material_scene* _Nullable* _Nonnull scene, \
            const material_error* _Nullable* _Nullable error), \
        MEANING("Bakes, copies and builds what the shapes state. The scene retains their programs and textures, and everything else can go when the call returns. A refusal names its place, as " \
                "shapes[1].surfaces[0]")) \
    OPERATION(scene_edit, \
        material_status, \
        (material_scene * scene, \
            const material_shape* shapes, \
            size_t count, \
            const uint32_t* _Nullable cancelled MEANING("Another thread sets it to 1 to stop the call after the command in flight"), \
            const material_error* _Nullable* _Nullable error), \
        MEANING("Takes the shapes as they are now and keeps every bake and form that stays the same, so a moved shape costs its place alone. The first shape of an object follows the first of that " \
                "object before, the second the second. A surface whose program or instance changes goes on from its first changed stage at the next change, as long as a quarter of the free memory " \
                "holds what came before it. A failure leaves the scene as it was")) \
    OPERATION(scene_bounds_read, material_bounds, (const material_scene* scene), MEANING("Least and most corner in meters")) \
    OPERATION(scene_shot_read, \
        material_shot, \
        (const material_scene* scene, material_view view, float aspect MEANING("Width of the picture over its height")), \
        MEANING("Usual shot that frames the scene from a direction")) \
    OPERATION(scene_render, \
        material_status, \
        (material_scene * scene, \
            const material_lighting* _Nullable lighting MEANING("Null for the photographic rig"), \
            const material_shot* shots MEANING("Pictures side by side from the left, each of one width"), \
            size_t count, \
            const material_picture* picture, \
            scheduling_pace pace, \
            const uint32_t* _Nullable cancelled MEANING("Another thread sets it to 1 to stop the call after the sample in flight"), \
            const material_error* _Nullable* _Nullable error), \
        MEANING("Returns once the picture is whole, or with material_status_cancelled and the whole samples it reached, which scene_samples_read counts and the next call goes on from. Shaded and " \
                "traced samples add to those the radiance texture holds until a shape, the lights, the camera or the shot changes, which starts them " \
                "anew. A denoised picture carries its history through all of these. Where no shape stands the picture shows the surroundings with no coverage")) \
    OPERATION(scene_samples_read, uint32_t, (const material_scene* scene, void* radiance), MEANING("Samples a texture holds of its last picture, 0 for one this scene never drew")) \
    OPERATION(scene_destroy, void, (material_scene* _Nullable scene))

MATERIAL_SCENE_OPERATIONS(MATERIAL_DECLARATION)

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
