#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/imaging/camera/lens.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/fiber.h"

#include "scene.h"
#include "texel.h"

#ifndef __METAL_VERSION__
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_path_side = 8, material_path_steps = 16, material_stored_paths = 1U << 19U, material_shaded_lamps = 3, material_sky_sectors = 8, material_sky_rows = 512, material_sun_rings = 96 };

enum { material_cube_columns = 3, material_cube_rows = 2 };

enum : uint32_t { material_slot_instances, material_slot_tables, material_slot_view, material_slot_lights, material_slot_openings, material_slot_paths };

enum : uint32_t {
    material_guide_normals,
    material_guide_diffuse,
    material_guide_specular,
    material_guide_depths,
    material_guide_motions,
    material_guide_roughness,
    material_guide_reflections,
    material_guide_changes,
    material_guide_count
};

enum : uint32_t { material_plane_radiance, material_plane_reflected, material_plane_guides };

enum : uint32_t {
    material_plane_identities = material_plane_guides + uint32_t{material_guide_count},
    material_plane_places,
    material_plane_steps,
    material_plane_parts,
    material_plane_depths,
    material_plane_formed_rows,
    material_plane_formed_parts,
    material_plane_count
};

CONSTANT uint64_t material_surface_rows = material_stored_rows(material_property_pores) - 1U;
CONSTANT uint64_t material_wall_rows =
    material_stored_rows(material_property_wall, material_property_wall_depth, material_property_second_wall, material_property_second_wall_depth, material_property_drop_slope);

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SURROUNDINGS]

struct material_sky_cell {
    packed_float3 toward MEANING("Direction of its brightest place in the panorama");
    float brightest MEANING("Luminance there");
    float level MEANING("Light it sends down on level ground, as luminance");
    float share MEANING("Part of the sky over that ground it covers");
};

struct material_sun_ring {
    packed_float3 radiance MEANING("Mean at this distance from the brightest place above the horizon");
    float brightness MEANING("Luminance of that mean");
    packed_float3 lean MEANING("Mean direction off that place, weighed by luminance");
    packed_float3 toward MEANING("Direction of that place in the panorama");
};

struct material_sky_patch {
    packed_float3 toward;
    float radius MEANING("Angle around that direction the map takes from the patch, 0 for none");
    packed_float3 radiance;
};

// --- [SHAPES]

struct material_grid {
    material_form form;
    uint32_t columns MEANING("Vertices across the grid a curved form is built of");
    uint32_t rows MEANING("Vertices down the grid");
    packed_float2 origin MEANING("Corner of the form on the maps");
    packed_float2 size MEANING("Part of the surface the form shows");
    float thickness;
    float rounding;
    float height MEANING("Height in meters every texel shares, 0 where rays meet the relief");
};

struct material_vertex {
    packed_float3 position MEANING("Point of the smooth form, which the relief stands on");
    packed_float3 outward MEANING("Way out for one meter of height");
    packed_float2 place MEANING("Meters from the corner of the surface the maps cover");
    float rise MEANING("Share of its height the relief has here, 0 for none");
};

enum __attribute__((flag_enum)) material_rim_flags : uint32_t {
    material_rim_flags_first MEANING("The surface goes on smoothly over the edge that faces the first corner") = 1U << 0U,
    material_rim_flags_second = 1U << 1U,
    material_rim_flags_third = 1U << 2U,
    material_rim_flags_joined = material_rim_flags_first | material_rim_flags_second | material_rim_flags_third,
    material_rim_flags_plain MEANING("Side or back of a body, which shows the color of its maps and not their slope") = 1U << 3U
};

struct material_rim {
    packed_float2 lean MEANING("How far the relief reaches past each corner for one meter of height, as shares of the two edges that leave the first corner, so that the faces of a hard edge meet")[3];
    material_rim_flags flags;
};

enum __attribute__((flag_enum)) material_part_flags : uint32_t {
    material_part_flags_none = 0U,
    material_part_flags_sheet MEANING("The form has no inside, as a plane without depth. Light crosses the thickness its material states there, and goes on in the open") = 1U << 0U,
    material_part_flags_pane MEANING("Light may cross it as a clear pane, whose color its shadow takes") = 1U << 1U
};

struct material_strand_grid {
    DEVICE_POINTER(material_strand_point) points MEANING("Control points of Catmull-Rom strands");
    DEVICE_POINTER(packed_float3x3) depths MEANING("Second order spherical harmonics of the logarithm of one plus the count of fibers toward a light, by squares, products and first powers");
    packed_float3 origin;
    float pitch;
    uint32_t columns;
    uint32_t rows;
    uint32_t layers;
};

struct material_part {
    material_texel uniform_texel MEANING("Rows every texel shares");
#ifdef __METAL_VERSION__
    metal::texture2d_array<float, metal::access::sample> rows MEANING("Rows that vary, one slice each");
#else
    uint64_t rows;
#endif
    uint64_t varying MEANING("Bit of every row of the texel the maps hold, in the order of their slices");
    DEVICE_POINTER(material_vertex) vertices;
    DEVICE_POINTER(material_strand_grid) strands;
    DEVICE_POINTER(uint32_t) indices MEANING("Corners of each triangle, null where they follow one another, or the first control point of each segment");
    DEVICE_POINTER(uint32_t) objects MEANING("Part each triangle belongs to, which counts on from the object of the shape, null for one");
    DEVICE_POINTER(material_rim) rims MEANING("How each triangle ends, null where the surface goes on smoothly over every edge");
#ifdef __METAL_VERSION__
    metal::texture2d<float, metal::access::read> ranges MEANING("Least and greatest height over squares of 2 by 2 cells and, level by level, over twice as many. Null where rays meet bare triangles");
#else
    uint64_t ranges;
#endif
    packed_float2 heights MEANING("Least and greatest height of all, 0 where rays meet bare triangles");
    float margin MEANING("Meters the relief is looked for past both");
    float depth MEANING("Scale of relief above the smooth form");
    packed_float2 extent MEANING("Meters the maps cover");
    uint32_t material MEANING("Number of the material in the identity plane");
    material_part_flags flags;
    shading_surface_fiber fiber MEANING("How light crosses each strand, unused by triangles");
};

struct material_frame {
    packed_float3x3 axes MEANING("Meters in the scene for one unit along each axis of the shape");
    packed_float3 origin;

#ifdef __METAL_VERSION__
    auto turned(const float3 vector) const -> float3 { return transform(axes) * vector; }

    auto placed(const float3 point) const -> float3 { return turned(point) + float3(origin); }
#endif
};

struct material_shape_instance {
    material_frame frame MEANING("From the space of the shape to the scene");
    material_frame previous MEANING("Frame before the last edit that moved the shape");
    uint32_t first MEANING("First of its parts in the table of all parts");
    uint32_t object;
    uint32_t cut;
    uint32_t moved MEANING("Edit of the scene that last moved it");
    uint32_t changed MEANING("Edit that last gave it another material or form");
    float outward MEANING("-1 where the frame mirrors the shape, which turns its triangles inside out");
};

struct material_tables {
    DEVICE_POINTER(material_shape_instance) instances;
    DEVICE_POINTER(material_part) parts;
    DEVICE_POINTER(packed_float3) corners MEANING("Origin of each part on its material, with 1 for a plane, -1 for space and 0 for a part read from maps");
    uint32_t faces MEANING("Triangles of the first part, for a lone plane");
};

struct material_triangles {
    DEVICE_POINTER(packed_float3) positions;
    DEVICE_POINTER(uint32_t) corners;
    DEVICE_POINTER(packed_float3) normals MEANING("Outward normal of each corner, null for flat faces");
    DEVICE_POINTER(packed_float2) coordinates MEANING("Texture coordinates of each corner, null to lay the maps on from the nearest axis");
    DEVICE_POINTER(uint32_t) order MEANING("Triangles of one part, null for all in their order");
    packed_float2 extent MEANING("Meters the maps cover");
    packed_float3 scale MEANING("Meters in the scene for one unit along each axis of the body");
    float rise MEANING("1 where the maps raise these triangles");
};

// --- [PATHS]

enum material_shading : uint32_t { material_shading_light, material_shading_surfaces, material_shading_guides, material_shading_points };

enum __attribute__((flag_enum)) material_path_state : uint32_t {
    material_path_state_ended = 0U,
    material_path_state_alive = 1U << 0U,
    material_path_state_buried = 1U << 1U,
    material_path_state_scattered = 1U << 2U,
    material_path_state_dispersed = 1U << 3U,
    material_path_state_beneath MEANING("The path left through the surface it met last, to the side that lies under its relief") = 1U << 4U
};

struct material_path {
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
};

struct material_path_view {
    shading_light_environment environment;
    shading_light_environment reflection;
    shading_light_environment background;
    shading_camera_view view MEANING("Camera, whose lens holds the size of one picture");
    shading_camera_pose previous MEANING("Camera of the picture before, for motion");
    shading_kernel_origin corner MEANING("Texel of the target the picture starts at");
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
    uint32_t row MEANING("First row in dispatch order of the strip whose paths are stored");
    uint32_t round MEANING("Dispatches this sample already took");
    uint32_t rounds MEANING("Dispatches the sample may take");
    uint32_t mask_count;
    material_shading shading;
    imaging_lens_focus focus;
    uint64_t formed MEANING("Bit of every row formed at the pixels of this picture, 0 to read all from the maps");
    DEVICE_POINTER(shading_light_mask) masks MEANING("Masks of the rig, which hide the surroundings behind them");
};

static_assert(sizeof(material_part) == sizeof(material_texel) + 112U && alignof(material_part) == 16U && sizeof(material_shape_instance) == 120U && sizeof(material_triangles) == 64U);
static_assert(sizeof(material_vertex) == 36U && sizeof(material_rim) == 28U && __builtin_offsetof(material_rim, flags) == 24U);
static_assert(sizeof(material_tables) == 32U && alignof(material_tables) == 8U && __builtin_offsetof(material_tables, corners) == 16U && __builtin_offsetof(material_tables, faces) == 24U);
static_assert(sizeof(material_path) == 136U && sizeof(material_path_view) == 552U && alignof(material_path_view) == 8U && __builtin_offsetof(material_path_view, view) == 144U);

#ifndef __METAL_VERSION__
}
#endif
