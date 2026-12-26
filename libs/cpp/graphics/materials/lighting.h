#pragma once

#include "../shading/fiber.h"
#include "../shading/lights.h"
#include "../shading/parameter.h"
#include "../shading/primitives.h"
#include "texel.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_most_bounces = 64, material_most_scatterings = 256, material_path_steps = 16, material_stored_paths = 1U << 19U, material_look_lamps = 3 };

// --- [TYPES] ---------------------------------------------------------------------------

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

#ifdef __METAL_VERSION__
typedef metal::texture2d_array<float, metal::access::sample> metal_layered_texture;
#define DEVICE_POINTER(type) const device type*
#else
typedef struct metal_layered_texture {
    uint64_t handle;
} metal_layered_texture;

#define DEVICE_POINTER(type) uint64_t
#endif

typedef enum material_form : uint32_t { material_form_plane, material_form_sphere, material_form_cube, material_form_positions } material_form;

typedef enum __attribute__((flag_enum)) material_path_state : uint32_t {
    material_path_state_ended = 0U,
    material_path_state_alive = 1U << 0U,
    material_path_state_buried = 1U << 1U,
    material_path_state_scattered = 1U << 2U
} material_path_state;

typedef enum material_ray : uint32_t { material_ray_path, material_ray_shadow, material_ray_kinds } material_ray;

typedef struct material_relief {
    material_form form;
    uint32_t columns MEANING("Vertices across the grid that carries the relief");
    uint32_t rows MEANING("Vertices down the grid");
    uint32_t height_slice MEANING("Slice of the baked rows holding the height of the outermost surface");
    packed_float2 extent PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Size of the surface the maps cover");
    packed_float2 origin PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Corner of the form on that surface");
    packed_float2 size PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Part of the surface the form shows, running right and down as seen from outside");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Depth of the body behind a plane, 0 for a sheet. Spheres and cubes are full, given positions a sheet") USUAL(0.0F, 0.1F);
    float rounding PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Radius of a cube's edges as a share of half its side") USUAL(0.02F, 0.3F);
    float height MEANING("Height in meters every texel shares when no slice holds it");
    packed_float3 center MEANING("Where the middle of the form stands in the scene, in meters");
    metal_packed_quaternion turn MEANING("Rotation of the form about its middle, all 0 for none");
} material_relief;

typedef struct material_vertex {
    packed_float3 position;
    packed_float3 across MEANING("Change of position per meter right on the surface, 0 on the walls of a body");
    packed_float3 down MEANING("Change of position per meter down on the surface");
    packed_float2 place MEANING("Meters from the corner of the surface the maps cover");
} material_vertex;

typedef struct material_strand_point {
    packed_float3 position;
    float radius PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Half the width of the strand here");
    packed_float2 place MEANING("Meters from the corner of the surface the maps cover, where the strand takes its color");
} material_strand_point;

typedef struct material_part {
    material_texel uniform_texel MEANING("Rows every texel shares");
    metal_layered_texture rows MEANING("Rows that vary, one slice each");
    DEVICE_POINTER(material_vertex) vertices;
    DEVICE_POINTER(material_strand_point) points MEANING("Control points of Catmull-Rom strands");
    DEVICE_POINTER(uint32_t) indices MEANING("Corners of each triangle, or the first control point of each segment");
    packed_float2 extent PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Size of the surface the maps cover");
    uint32_t varying MEANING("Bit of every row of the texel the maps hold, in the order of their slices");
    uint32_t reserved;
    metal_fiber fiber MEANING("How light crosses each strand, unused by triangles");
} material_part;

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
    material_path_state state;
} material_path;

typedef struct material_camera {
    packed_float3 eye MEANING("Position the view is taken from, in meters");
    float perspective PARAMETER(parameter_unit_one, 0.0F, 1.0F, "1 spreads rays from the eye, 0 keeps them parallel");
    packed_float3 forward MEANING("Unit direction of view");
    float nearest PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance whose depth is 1");
    packed_float3 across MEANING("From the middle of the picture to its right edge, in meters for parallel rays and at unit distance for spreading ones");
    float farthest PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance whose depth is 0");
    packed_float3 up MEANING("From the middle of the picture to its upper edge");
    float reserved;
} material_camera;

typedef struct material_shot {
    material_camera camera;
    material_camera previous MEANING("Camera of the frame before, for motion");
    packed_float2 jitter MEANING("Shift of every primary ray in pixels, as a temporal scaler asks. Not a number draws one for each sample");
    uint32_t frame MEANING("Samples already gathered in the picture");
    uint32_t samples PARAMETER(parameter_unit_one, 1.0F, 65536.0F, "Paths through every pixel in this pass, one for each dispatch");
    uint32_t bounces PARAMETER(parameter_unit_one, 0.0F, material_most_bounces, "Surfaces a path meets after the first") USUAL(2.0F, 16.0F);
    uint32_t scatterings PARAMETER(parameter_unit_one, 1.0F, material_most_scatterings, "Scattering events along a path before diffusion takes over") USUAL(8.0F, 24.0F);
    uint32_t seed;
    float brightest MEANING("Most light one bounced path may add, in W/(m² sr). Infinity removes nothing");
    float white_luminance PARAMETER(parameter_unit_candela_per_square_meter, 0.0F, INFINITY, "Luminance of a radiance of 1") USUAL(1.0F, 1000.0F);
    float exterior_ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Refractive index around the body");
} material_shot;

typedef struct material_view {
    metal_environment environment;
    material_shot shot;
    metal_grid_origin size MEANING("Pixels of the whole picture");
    metal_grid_origin corner MEANING("Texel of the target the picture starts at");
    uint32_t light_count;
    uint32_t row MEANING("First row of the strip whose paths are stored");
    uint32_t round MEANING("Dispatches this sample already took");
    uint32_t rounds MEANING("Dispatches the sample may take");
} material_view;

typedef struct material_survey {
    material_texel texel MEANING("Rows of the first texel");
    uint32_t varying MEANING("Bit of every row another texel differs in");
    uint32_t reserved[3];
} material_survey;

static_assert(sizeof(material_relief) == 80U && alignof(material_relief) == 4U);
static_assert(sizeof(material_vertex) == 44U && alignof(material_vertex) == 4U);
static_assert(sizeof(material_camera) == 64U && alignof(material_camera) == 4U);
static_assert(sizeof(material_shot) == 168U && alignof(material_shot) == 4U);
static_assert(sizeof(material_strand_point) == 24U && alignof(material_strand_point) == 4U);
static_assert(sizeof(material_part) == sizeof(material_texel) + 64U && alignof(material_part) == 16U);
static_assert(sizeof(material_path) == 112U && alignof(material_path) == 4U);
static_assert(sizeof(material_view) == 248U && alignof(material_view) == 8U && __builtin_offsetof(material_view, size) == 216U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif
