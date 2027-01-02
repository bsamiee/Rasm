#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"

#include "texel.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/surfaces/flakes.h"
#include "graphics/shading/surfaces/lit_surface.h"
#else
#include <stddef.h>
#include <stdint.h>

#include "geometry/meshes/body.h"
#include "graphics/imaging/camera/lens.h"
#include "graphics/scheduling/pace.h"
#include "graphics/scheduling/queue.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/surfaces/fiber.h"

#include "bake.h"
#include "design.h"
#include "library.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) material_form : uint32_t {
    material_form_plane,
    material_form_sphere,
    material_form_cube,
    material_form_positions MEANING("Sheet through a texture of points"),
    material_form_mesh MEANING("Triangles of a body with a material for each of its slots"),
    material_form_strands MEANING("Catmull-Rom fibers, as hair, pile or grass")
} material_form;

typedef struct material_strand_point {
    packed_float3 position PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Control point of the strand in the frame of its shape");
    float radius PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Half the width of the strand here");
    packed_float2 place PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Where the strand takes its color, from the corner of the surface the maps cover");
} material_strand_point;

static_assert(sizeof(material_strand_point) == 24U && alignof(material_strand_point) == 4U);

enum { material_most_bounces = 64, material_most_scatterings = 256 };

enum : uint32_t { material_usual_settled = 256U };

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

typedef struct REFERENCE SENDABLE material_lighting material_lighting;
typedef struct REFERENCE SENDABLE material_scene material_scene;

ROWS(shading_light);

ROWS(shading_light_mask);

ROWS(shading_lamp);

typedef struct SUBJECT(light) material_surroundings {
    METAL_OBJECT(MTLTexture) _Nullable panorama MEANING("Equirectangular scene in linear light");
    METAL_OBJECT(MTLTexture) _Nullable radiance MEANING("Weighted octahedral map with all levels in place of the panorama");
    shading_light_studio backdrop MEANING("Surroundings without a map");
    packed_quaternion turn PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Rotation from the scene to the map");
    packed_float3 gain PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Factor on the radiance") USUAL(0.0F, 4.0F);
    uint32_t enabled MEANING("0 takes the surroundings of the lighting and leaves both map references empty");
} material_surroundings;

typedef struct MEANING("What lights a scene: lamps as they stand in it, what stands before them and what surrounds them. shading_rig_place gives it for a rig stated by angles") SUBJECT(light)
    material_light_sources {
    shading_light_rows lights MEANING("Up to 256 lights with positions in units of size, reserving one place for the sun of a selected panorama. Picture and profile handles borrow MTLTextures. "
                                      "Each light sets masks and mask_count to 0 because the rig supplies the masks");
    shading_light_mask_rows masks
        MEANING("Up to 8 windows, blinds, leaves and dark cards, with places in units of size and MTLTextures in the handles of their pictures. Each hides what lies behind it, "
                "lights and surroundings alike, in shade and in mirrors, and is itself not in the picture");
    shading_lamp_rows emitters MEANING("Spectra the lights name by their place in this list, counted from 1. A light with emitter 0 uses its color alone");
    METAL_OBJECT(MTLTexture) _Nullable panorama MEANING("Equirectangular map of the surroundings in linear light, its middle row level");
    METAL_OBJECT(MTLTexture)
    _Nullable radiance MEANING("Equal-area octahedral MTLTexture in linear light with sampling weights in alpha and all levels, as effect_sky_role_radiance gives it. Takes the place of a panorama");
    shading_light_studio backdrop MEANING("Surroundings without a map");
    packed_quaternion turn PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Rotation from the scene to the map, all 0 for none");
    packed_float3 gain PARAMETER(parameter_unit_one,
        0.0F,
        INFINITY,
        "Factor on the radiance of the surroundings. Most outdoor maps are balanced for daylight of about 5,300 K and look too blue beside a computed sky or a lamp stated in kelvin, which 1.15, 1, "
        "0.8 undoes") USUAL(0.0F, 4.0F);
    float sun PARAMETER(parameter_unit_one,
        0.0F,
        INFINITY,
        "Factor on the sun of a panorama, which stands as a distant light and casts shadows. 1 keeps the light the file holds, 0 gives it the light a clear sky would for the height it stands at, as "
        "most files cut it off") USUAL(0.0F, 4.0F);
    float size PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Meters one unit of a light's position and size spans. 0 fits the rig to the scene it lights, around its middle");
    uint32_t side MEANING("Texels along each edge of the sampled map, a power of 2, 0 for 512");
    uint32_t filtered_side MEANING("Texels along each edge of its sharpest filtered level, a power of 2 of at least 32, 0 for 128");
    material_surroundings reflection MEANING("What appears in mirrors and glossy reflections");
    material_surroundings background MEANING("What the camera sees beyond the scene");
} material_light_sources;

// --- [SHAPES]

typedef struct SUBJECT(light) material_surface {
    material_texel texel MEANING("Rows an array of baked rows leaves out, or the whole of an even surface");
    material_program* _Nullable program MEANING("Material the scene bakes over the extent, in place of given rows");
    const material_instance* _Nullable instance MEANING("Pictures and fields of this surface alone, null for those of the program");
    METAL_OBJECT(MTLTexture) _Nullable rows MEANING("Array texture of baked rows, null for an even surface");
    const material_environment* _Nullable environment MEANING("Surroundings of the program, null for what the bake measures by itself");
    uint64_t row_mask MEANING("Bit of every row the array holds, as in material_bake");
    packed_float2 extent PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Size the maps cover before they repeat. 0 for the size of the shape, then the width the program shows itself at");
    packed_float3 corner PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Point in the material under the first corner of the bake");
    uint32_t texels MEANING("Texels of that bake along its longer side, 0 for 1,024");
    uint32_t identity PARAMETER(parameter_unit_one, 0U, 0xFFFFFFFU, "Number the caller gives this material, which the identity plane shows");
    const float* _Nullable depth MEANING("Scale of the relief and its shadows, null for 1 as baked, 0 for a flat face");
} material_surface;

typedef struct SUBJECT(form) material_shape {
    const material_surface* surfaces MEANING("Material of each slot of a mesh, the last one for any slot past them. Every other form takes the first");
    size_t surface_count;
    material_form form;
    uint32_t cells
        MEANING("Cells along the longer side of the grid a sphere, a cube or given positions are built of, 0 for as many as the curve needs, or one on each texel of the positions up to 1,024. "
                "Relief is as fine as its maps on any of them, and a plane or a mesh takes none");
    packed_float2 origin PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Corner of the form on the maps");
    packed_float2 size PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Part of the surface the form shows, running right and down as seen from outside. 0 for the extent of the maps");
    float thickness PARAMETER(
        parameter_unit_meter, 0.0F, INFINITY, "Depth of the body behind a plane, 0 for a sheet, whose glass is as thick as its material states. Spheres and cubes are full, given positions a sheet")
        USUAL(0.0F, 0.1F);
    float rounding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Radius of a cube's edges as a share of half its side, 0 for 0.1") USUAL(0.02F, 0.3F);
    packed_float3 center MEANING("Where the middle of a form, or the origin of a mesh, stands in the scene, in meters");
    packed_quaternion turn MEANING("Rotation about that place, all 0 for none");
    METAL_OBJECT(MTLTexture) _Nullable positions MEANING("Texture of points in meters with coverage in alpha, for material_form_positions");
    const mesh_body* _Nullable mesh
        MEANING("Triangles of material_form_mesh, copied. One unit of its coordinates spans the maps, and a body without them takes the maps from the axis each triangle faces most");
    const material_strand_point* _Nullable points MEANING("Catmull-Rom control points of material_form_strands, copied");
    size_t point_count;
    const uint32_t* _Nullable segments MEANING("First control point of each segment, copied");
    size_t segment_count;
    uint64_t contents MEANING("Revision of what the pointers of this shape and its surfaces lead to, programs and instances aside, which are always compared. 0 compares the values of the lists "
                              "and which textures they name, so another texture of the same size counts as a change. A fresh number for pixels changed in place. Shapes and surfaces with the same "
                              "nonzero number hold the same contents wherever they lie");
    shading_surface_fiber fiber MEANING("How light crosses each strand. The maps color it, say what glows in it and how open the pile is there. Scales open toward its last control point");
    uint32_t object MEANING("Number the caller gives this object, to which the identity plane adds the part of a mesh");
    uint32_t cut PARAMETER(parameter_unit_one, 0U, 15U, "Cutting plane that opened this surface, counted from 1. 0 for a surface of the model");
} material_shape;

typedef struct material_bounds {
    packed_float3 least;
    packed_float3 most;
} material_bounds;

// --- [SHOTS]

typedef struct SUBJECT(form) material_view {
    packed_float3 toward PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Direction from the middle of the scene to the camera, of any length");
    packed_float3 up PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Direction that points up in the picture, all 0 for +z, or for +y where the camera looks along z");
    float distance PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Radii of the scene from its middle to the camera, which stays outside them. 0 for a picture without perspective") USUAL(1.5F, 10.0F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Part of what frames the whole scene that the picture shows around its middle, 0 for all of it") USUAL(0.05F, 1.0F);
} material_view;

typedef enum __attribute__((enum_extensibility(closed))) material_method : uint32_t {
    material_method_shaded MEANING("First surface under filtered light, with shadows cast by its own relief. One plane needs no ray tracing"),
    material_method_traced MEANING("Paths gathered over passes, which end at the true light"),
    material_method_denoised
    MEANING("One frame of a moving view, a few paths cleaned and enlarged to the size of the picture. While nothing changes from call to call the frames gather as well, and lead over to the "
            "true light without a jump"),
    material_method_formed MEANING("As shaded, with each program formed at the pixels of the picture, sharp however near the camera comes. Rain, wash and regions stay as coarse as one look over the "
                                   "whole surface finds them, and strands, given rows and drawn units show their maps"),
    material_method_surfaces MEANING("What a filter reads beside a traced picture, seen through clear panes: the color of the surfaces in the radiance and their normals in the reflected part. Both "
                                     "gather over the samples, 32 for a still")
} material_method;

typedef struct material_sampling {
    material_method method;
    float scale PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Side of the traced picture over the side of a denoised one, 0 for 1. No smaller than the device can enlarge") USUAL(0.33F, 1.0F);
    uint32_t samples PARAMETER(parameter_unit_one, 1.0F, 65536.0F, "Samples of every pixel this call adds, one for each dispatch");
    uint32_t bounces PARAMETER(parameter_unit_one, 0.0F, material_most_bounces, "Surfaces a path meets after the first") USUAL(2.0F, 16.0F);
    uint32_t scatterings PARAMETER(parameter_unit_one, 1.0F, material_most_scatterings, "Scattering events along a path before diffusion takes over") USUAL(8.0F, 24.0F);
    uint32_t settled PARAMETER(parameter_unit_one, 0.0F, 65535.0F, "Total samples per pixel to finish a denoised picture at rest across draws, 0 for material_usual_settled") USUAL(64.0F, 1024.0F);
    uint32_t seed SEED("Another number draws other grain");
    float brightest PARAMETER(parameter_unit_watt_per_square_meter_steradian, 0.0F, INFINITY, "Most light one bounced path may add. Infinity removes nothing") USUAL(1.0F, 100.0F);
    float white_luminance PARAMETER(parameter_unit_candela_per_square_meter, 0.0F, INFINITY, "Luminance of a radiance of 1") USUAL(1.0F, 1000.0F);
    float exterior_ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Refractive index around the shapes");
} material_sampling;

typedef struct material_shot {
    shading_camera_view view MEANING("Camera, coding of its depth plane and shift. The size of the picture replaces that of the lens");
    material_sampling sampling;
    uint32_t centered MEANING("1 to send every ray through the shifted middle of its pixel, as an outside temporal scaler asks. 0 spreads them over the pixel");
    uint32_t restarts MEANING("1 to forget what the texture holds, as for one whose pixels came from elsewhere");
    imaging_lens_focus focus
        MEANING("Lens the light comes through, with a round opening as wide as its focal length over its f-number, in meters of the scene. An f-number of 0 is a pinhole, which draws "
                "everything sharp. "
                "The width of the picture stays that of the camera, and the planes beside the light stay those of the ray through the middle of the lens");
} material_shot;

typedef struct MEANING("Outputs of equal size in separate storage, each clear of the textures supplied to the scene and its lighting. Only follows names an earlier picture") material_picture {
    METAL_OBJECT(MTLTexture)
    radiance MEANING("Linear light with coverage in alpha, in any storage. Traced light gathers in 32-bit float and any other in 16 or 32-bit float, both read and written by shaders. A "
                     "denoised picture takes any format shaders write");
    METAL_OBJECT(MTLTexture)
    _Nullable reflected MEANING("Part of the radiance mirrored by the surface shown or by a pane before it, which moves with its image. Gathered as the radiance is, in a texture of the same "
                                "kind. A denoised picture has none");
    METAL_OBJECT(MTLTexture)
    _Nullable normals MEANING("Shading normal in the scene. This and every plane below is null where nobody reads it. All but the identities show the first surface that is no clear pane, "
                              "through the middle of each pixel, and are drawn as the picture starts anew");
    METAL_OBJECT(MTLTexture) _Nullable diffuse MEANING("Share of light the surface scatters, after the panes before it");
    METAL_OBJECT(MTLTexture) _Nullable specular MEANING("Share of light it mirrors straight on, after the panes before it");
    METAL_OBJECT(MTLTexture) _Nullable depths MEANING("Distance along the view in the coding of the shot");
    METAL_OBJECT(MTLTexture)
    _Nullable motions
        MEANING("Pixels right and down from this picture to the one before in the same radiance texture. Two lanes more, as in shading_motion_field_frame, hold the share of its history a "
                "pixel keeps and the meters the surface stood farther away then");
    METAL_OBJECT(MTLTexture) _Nullable roughness;
    METAL_OBJECT(MTLTexture)
    _Nullable reflections MEANING("Meters from the surface to what the first surface met mirrors there, so a denoiser can follow a reflection past it. Below 0 where a pane mirrors something "
                                  "nearer than the surface behind it");
    METAL_OBJECT(MTLTexture) _Nullable changes MEANING("1 where the shape seen changed its material or form since the picture before");
    METAL_OBJECT(MTLTexture)
    _Nullable identities
        MEANING("Two 32-bit unsigned channels holding the object with its part, the material and the cut of the first surface met, panes too, as viewport_identity_packed lays them out");
    METAL_OBJECT(MTLTexture)
    _Nullable follows
        MEANING("Radiance texture this view was drawn into before, null for the same one. Motion counts from there, and a denoised view keeps its frames across textures, so it can go through a ring "
                "of them. Shaded and traced light gathers in the texture itself and starts anew in another");
} material_picture;

// --- [VALUES] --------------------------------------------------------------------------

PRESET(material_view, face) = {.toward = {0.0F, 0.0F, 1.0F}, .share = 1.0F};
PRESET(material_view, grazing) = {.toward = {-0.27F, -0.75F, 0.6F}, .distance = 2.5F, .share = 1.0F};
PRESET(material_view, close) = {.toward = {0.0F, 0.0F, 1.0F}, .share = 0.18F};
PRESET(material_view, corner) = {.toward = {-0.56F, -0.7F, 0.45F}, .distance = 6.0F, .share = 1.0F};

PRESET(material_sampling, quick) = {.method = material_method_traced, .samples = 48U, .bounces = 8U, .scatterings = 32U, .brightest = 10.0F, .white_luminance = 1.0F, .exterior_ior = 1.0F};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Whether this device draws every shape by every method. One shaded plane is drawn on all of them") bool material_scene_supported(const material_library* library);

[[gnu::nothrow]] MEANING("Null takes the usual rig, the first look the listing gives a shading_light_rig, at the size of the scene. The lighting retains its textures and makes the levels of any that "
                         "has one alone. A refusal names its place, as lights[2].picture") scheduling_status
material_lighting_create(material_library* library, const material_light_sources* _Nullable sources, material_lighting* _Nullable* _Nonnull lighting, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Takes the sources as they are now. The map of the surroundings stays while its source and both sides do, and so do the levels of every texture it holds, so a moved lamp "
                         "costs nothing on the GPU. A picture under way keeps the light it began with, and a failure leaves the lighting as it was") scheduling_status
material_lighting_edit(material_lighting* lighting, const material_light_sources* _Nullable sources, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Sources in host form, with texture object handles. The lighting owns the lists and selected textures until its next successful edit or destruction. Exclude edits while "
                         "reading both sources and environment, copying the lists and retaining the textures") material_light_sources
material_lighting_sources_read(const material_lighting* lighting __attribute__((lifetimebound)));

[[gnu::nothrow]]
MEANING("GPU resource IDs of the surroundings without the sun of a panorama. The two texture outputs borrow the maps until the next successful edit or destruction. Retain both maps under the same "
        "exclusion as the sources to keep these IDs valid") shading_light_environment
material_lighting_environment_read(const material_lighting* lighting,
    METAL_OBJECT(MTLTexture) _Nullable* _Nullable radiance,
    METAL_OBJECT(MTLTexture) _Nullable* _Nullable filtered,
    shading_light* _Nullable sun MEANING("Sun lifted out of the panorama, as it lights the scene. Dark where none stands out"));

[[gnu::nothrow]] MEANING("Releases the lighting and its references to the environment maps") void material_lighting_destroy(material_lighting* _Nullable lighting);

[[gnu::nothrow]] MEANING("Bakes, copies and builds what the shapes state. The scene retains their programs and textures, and everything else can go when the call returns. A refusal names its place, "
                         "as shapes[1].surfaces[0]") scheduling_status
material_scene_create(material_library* library,
    const material_shape* shapes,
    size_t count,
    const uint32_t* _Nullable cancelled MEANING("Another thread sets it to 1 to stop the call after the command in flight"),
    material_scene* _Nullable* _Nonnull scene,
    void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Takes the shapes as they are now and keeps every bake and form that stays the same, so a moved shape costs its place alone and shapes stated again cost nothing. The first "
                         "shape of an object follows the first of that object before, the second the second. A surface whose program or instance changes goes on from its first changed stage at the "
                         "next change, as long as a quarter of the free memory holds what came before it. A failure leaves the scene as it was") scheduling_status
material_scene_edit(material_scene* scene,
    const material_shape* shapes,
    size_t count,
    const uint32_t* _Nullable cancelled MEANING("Another thread sets it to 1 to stop the call after the command in flight"),
    void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Least and most corner in meters") material_bounds material_scene_bounds_read(const material_scene* scene);

[[gnu::nothrow]] MEANING("Usual shot that frames the scene from a direction. An invalid aspect leaves the view empty") material_shot material_scene_shot_read(
    const material_scene* scene, material_view view, float aspect MEANING("Width of the picture over its height"));

[[gnu::nothrow]]
MEANING("Returns once the picture is whole, or with scheduling_status_cancelled and the whole samples it reached, which scene_samples_read counts and the next call goes on from. Shaded and traced "
        "samples add to those the radiance texture holds until a shape, the lights, the camera or the shot changes, which starts them anew. A denoised picture carries its history through all of "
        "these, and through the sizes a window passes on its way to another. Where no shape stands the picture shows the surroundings with no coverage") scheduling_status
material_scene_render(material_scene* scene,
    const material_lighting* _Nullable lighting MEANING("Null for the usual rig"),
    const material_shot* shots MEANING("Pictures side by side from the left, each of one width"),
    size_t count,
    const material_picture* picture,
    scheduling_pace pace,
    const uint32_t* _Nullable cancelled MEANING("Another thread sets it to 1 to stop the call after the sample in flight"),
    void* _Nullable* _Nullable error);

[[gnu::nothrow]]
MEANING("Samples a texture holds of its last picture, 0 for one this scene never drew. A denoised picture counts those it gathered at rest, and is finished at the number its sampling states") uint32_t
material_scene_samples_read(const material_scene* scene, METAL_OBJECT(MTLTexture) radiance);

[[gnu::nothrow]] MEANING("Releases the scene and the samples it has accumulated") void material_scene_destroy(material_scene* _Nullable scene);

#pragma clang assume_nonnull end

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto lit_surface(const thread material_texel& texel,
    const graphics::shading::Tangent_plane plane,
    const float3 toward,
    const graphics::shading::Glints glints = {},
    const bool walks = false,
    const float depth = 1.0F) -> graphics::shading::Lit_surface {
    const float power = depth * depth;
    const graphics::shading::Surface_relief relief{
        .base = {depth * float2(texel.slope), power * texel.slope_variance, power * float2(texel.slope_covariance)},
        .coat = {depth * float2(texel.coat_slope), power * texel.coat_slope_variance, power * float2(texel.coat_slope_covariance)},
        .spread_slope = depth * float2(texel.spread_slope),
        .drop_slope = float2(texel.drop_slope),
        .sky = float3(depth * float2(texel.sky.x, texel.sky.y), texel.sky.z),
        .wall = float4(float2(texel.wall), texel.wall_lean, texel.wall_roughness),
        .second_wall = float4(float2(texel.second_wall), texel.second_wall_lean, texel.second_wall_roughness),
        .visibility = metal::mix(1.0F, texel.visibility, metal::saturate(depth)),
        .coat_depth = metal::fdim(texel.coat_height, texel.height),
        .wall_depth = texel.wall_depth,
        .wall_share = texel.wall_share,
        .wall_from = texel.wall_from,
        .second_wall_depth = texel.second_wall_depth,
        .second_wall_share = texel.second_wall_share,
        .second_wall_from = texel.second_wall_from,
        .cavity = texel.cavity,
        .front_glass = texel.front_glass,
        .drop_index = texel.drop_index,
    };
    return graphics::shading::Lit_surface::facing(texel.surface, relief, plane, toward, glints, walks);
}

#endif
