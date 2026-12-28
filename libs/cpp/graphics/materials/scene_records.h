#pragma once

#include "geometry.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/fiber.h"
#include "texel.h"

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_path_steps = 16, material_stored_paths = 1U << 19U, material_shaded_lamps = 3, material_sky_sectors = 8, material_sky_rows = 512, material_sun_rings = 96 };

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef __METAL_VERSION__
typedef metal::texture2d_array<float, metal::access::sample> metal_layered_texture;
#else
typedef struct metal_layered_texture {
    uint64_t handle;
} metal_layered_texture;
#endif

// --- [SURROUNDINGS]

typedef struct material_sky_cell {
    packed_float3 toward MEANING("Direction of its brightest place in the panorama");
    float brightest MEANING("Luminance there");
    float level MEANING("Light it sends down on level ground, as luminance");
    float share MEANING("Part of the sky over that ground it covers");
} material_sky_cell;

typedef struct material_sun_ring {
    packed_float3 radiance MEANING("Mean at this distance from the brightest place above the horizon");
    float brightness MEANING("Luminance of that mean");
    packed_float3 lean MEANING("Mean direction off that place, weighed by luminance");
    packed_float3 toward MEANING("Direction of that place in the panorama");
} material_sun_ring;

typedef struct material_sky_patch {
    packed_float3 toward;
    float radius MEANING("Angle around that direction the map takes from the patch, 0 for none");
    packed_float3 radiance;
} material_sky_patch;

// --- [SHAPES]

typedef struct material_relief {
    material_form form;
    uint32_t columns MEANING("Vertices across the grid that carries the relief");
    uint32_t rows MEANING("Vertices down the grid");
    uint32_t height_slice MEANING("Slice of the baked rows holding the height of the outermost surface");
    packed_float2 extent MEANING("Meters the maps cover");
    packed_float2 origin MEANING("Corner of the form on the maps");
    packed_float2 size MEANING("Part of the surface the form shows");
    float thickness;
    float rounding;
    float height MEANING("Height in meters every texel shares when no slice holds it");
} material_relief;

typedef struct material_vertex {
    packed_float3 position;
    packed_float3 across MEANING("Change of position per meter right on the surface, 0 on the walls of a body");
    packed_float3 down MEANING("Change of position per meter down on the surface");
    packed_float2 place MEANING("Meters from the corner of the surface the maps cover");
} material_vertex;

typedef struct material_part {
    material_texel uniform_texel MEANING("Rows every texel shares");
    metal_layered_texture rows MEANING("Rows that vary, one slice each");
    uint64_t varying MEANING("Bit of every row of the texel the maps hold, in the order of their slices");
    DEVICE_POINTER(material_vertex) vertices;
    DEVICE_POINTER(material_strand_point) points MEANING("Control points of Catmull-Rom strands");
    DEVICE_POINTER(uint32_t) indices MEANING("Corners of each triangle, null where they follow one another, or the first control point of each segment");
    DEVICE_POINTER(uint32_t) objects MEANING("Part each triangle belongs to, which counts on from the object of the shape, null for one");
    packed_float2 extent MEANING("Meters the maps cover");
    uint32_t material MEANING("Number of the material in the identity plane");
    uint32_t sheet MEANING("1 where the form has no inside, as a plane without depth. Light crosses the thickness its material states there, and goes on in the open");
    metal_fiber fiber MEANING("How light crosses each strand, unused by triangles");
} material_part;

typedef struct material_frame {
    metal_packed_float3x3 axes MEANING("Meters in the scene for one unit along each axis of the shape");
    packed_float3 origin;

#ifdef __METAL_VERSION__
    auto turned(const float3 vector) const -> float3 { return transform(axes) * vector; }

    auto placed(const float3 point) const -> float3 { return turned(point) + float3(origin); }
#endif
} material_frame;

typedef struct material_shape_instance {
    material_frame frame MEANING("From the space of the shape to the scene");
    material_frame previous MEANING("Frame before the last edit that moved the shape");
    uint32_t first MEANING("First of its parts in the table of all parts");
    uint32_t object;
    uint32_t cut;
    uint32_t moved MEANING("Edit of the scene that last moved it");
    uint32_t changed MEANING("Edit that last gave it another material or form");
    float outward MEANING("-1 where the frame mirrors the shape, which turns its triangles inside out");
} material_shape_instance;

typedef struct material_tables {
    DEVICE_POINTER(material_shape_instance) instances;
    DEVICE_POINTER(material_part) parts;
} material_tables;

typedef struct material_triangles {
    DEVICE_POINTER(packed_float3) positions;
    DEVICE_POINTER(uint32_t) corners;
    DEVICE_POINTER(packed_float3) normals MEANING("Outward normal of each corner, null for flat faces");
    DEVICE_POINTER(packed_float2) coordinates MEANING("Texture coordinates of each corner, null to lay the maps on from the nearest axis");
    DEVICE_POINTER(uint32_t) order MEANING("Triangles of one part, null for all in their order");
    packed_float2 extent MEANING("Meters the maps cover");
    packed_float3 scale MEANING("Meters in the scene for one unit along each axis of the body");
    uint32_t reserved;
} material_triangles;

// --- [PATHS]

typedef enum __attribute__((flag_enum)) material_path_state : uint32_t {
    material_path_state_ended = 0U,
    material_path_state_alive = 1U << 0U,
    material_path_state_buried = 1U << 1U,
    material_path_state_scattered = 1U << 2U,
    material_path_state_dispersed = 1U << 3U
} material_path_state;

typedef enum material_ray : uint32_t { material_ray_path, material_ray_shadow, material_ray_kinds } material_ray;

typedef struct material_path {
    packed_float3 origin MEANING("Where the path stands, in meters");
    float density MEANING("Chance per solid angle its direction was drawn with, infinite from the camera");
    packed_float3 direction;
    float crossed MEANING("Meters through panes since that draw");
    packed_float3 throughput;
    float strength MEANING("Weight of all lamps together where that draw was made");
    packed_float3 radiance;
    float asymmetry MEANING("Direction the body around the path scatters in, from backward to forward");
    packed_float3 entry MEANING("Normal where the path went under the surface");
    uint32_t bounce MEANING("Surfaces met");
    packed_float3 absorption MEANING("Absorption of the body around the path in 1/m, 0 in the open");
    uint32_t walked MEANING("Scattering events met");
    packed_float3 scattering MEANING("Scattering of that body in 1/m");
    packed_float3 reflected MEANING("Part of the radiance the surface shown, or a pane before it, mirrored");
    packed_float3 mirrored MEANING("Share of what the path still brings back that counts as such");
    material_path_state state;
} material_path;

typedef struct material_path_view {
    metal_environment environment;
    shading_camera_view view MEANING("Camera, whose lens holds the size of one picture");
    shading_camera_pose previous MEANING("Camera of the picture before, for motion");
    metal_grid_origin corner MEANING("Texel of the target the picture starts at");
    uint32_t light_count;
    uint32_t centered;
    uint32_t frame;
    uint32_t bounces;
    uint32_t scatterings;
    uint32_t seed;
    float brightest;
    float white_luminance;
    float exterior_ior;
    uint32_t seen MEANING("Edit of the scene the picture before showed");
    uint32_t row MEANING("First row of the strip whose paths are stored");
    uint32_t round MEANING("Dispatches this sample already took");
    uint32_t rounds MEANING("Dispatches the sample may take");
    uint32_t mask_count;
    uint64_t formed MEANING("Bit of every row formed at the pixels of this picture, 0 to read all from the maps");
    DEVICE_POINTER(light_mask) masks MEANING("Masks of the rig, which hide the surroundings behind them");
} material_path_view;

static_assert(sizeof(material_sky_cell) == 24U && sizeof(material_sun_ring) == 40U && sizeof(material_sky_patch) == 28U);
static_assert(sizeof(material_relief) == 52U && alignof(material_relief) == 4U);
static_assert(sizeof(material_vertex) == 44U && alignof(material_vertex) == 4U);
static_assert(sizeof(material_part) == sizeof(material_texel) + 80U && alignof(material_part) == 16U);
static_assert(sizeof(material_frame) == 48U && alignof(material_frame) == 4U);
static_assert(sizeof(material_shape_instance) == 120U && alignof(material_shape_instance) == 4U);
static_assert(sizeof(material_tables) == 16U && alignof(material_tables) == 8U);
static_assert(sizeof(material_triangles) == 64U && alignof(material_triangles) == 8U);
static_assert(sizeof(material_path) == 136U && alignof(material_path) == 4U);
static_assert(sizeof(material_path_view) == 424U && alignof(material_path_view) == 8U && __builtin_offsetof(material_path_view, view) == 48U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif
