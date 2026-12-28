#pragma once

#include "graphics/imaging/analysis/stripes.h"
#include "graphics/imaging/print/sheet_light.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#else
#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_mosaic_margin = 4, imaging_mosaic_lanes = 4, imaging_mosaic_strip = 32, imaging_mosaic_window = 24 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Mosaic_finish {
    float grout;
    float bevel;
    packed_float2 light;
} Mosaic_finish;

typedef struct Mosaic_sites {
    float pitch;
    metal_noise_source_parameters cells;
    metal_seed_parameters seed;
    Mosaic_finish finish;
} Mosaic_sites;

// --- [ARRANGEMENTS]

typedef enum imaging_mosaic_arrangement : uint32_t {
    imaging_mosaic_arrangement_lattice MEANING("A grid, or sites scattered from one"),
    imaging_mosaic_arrangement_rows MEANING("Rows of tesserae along the form of the picture"),
    imaging_mosaic_arrangement_points MEANING("A tessera at each point the caller supplies"),
    imaging_mosaic_arrangement_drawing MEANING("The regions of a picture of numbers, as glass between leads")
} imaging_mosaic_arrangement;

typedef struct imaging_mosaic_cuts {
    float scatter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its cell in which the site of a piece lies away from the middle, 0 for a regular grid");
    float exponent PARAMETER(parameter_unit_one, 0.25F, INFINITY, "Exponent of the distance that divides the ground between two sites, 2 for straight cuts") USUAL(1.0F, 4.0F);
    float wander PARAMETER(parameter_unit_one, 0.0F, 4.0F, "How far a cut strays from its course, in pieces") USUAL(0.0F, 0.3F);
    metal_seed_parameters seed;
} imaging_mosaic_cuts;

typedef struct imaging_mosaic_grid {
    uint32_t columns MEANING("Pieces across the picture, which they fit a whole number of times");
    uint32_t rows MEANING("Pieces down the picture");
    imaging_mosaic_cuts cuts;
} imaging_mosaic_grid;

typedef struct imaging_mosaic_fitting {
    float settled PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way each round moves a tessera to the middle of the room it has");
    float fitted PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share in which it takes the size of that room, 0 to keep the size its row or point gave it");
    float slack PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Share by which it may be cut larger than its size to close a gap. What remains is mortar") USUAL(0.0F, 0.3F);
} imaging_mosaic_fitting;

typedef struct imaging_mosaic_laying {
    packed_float2 extent MEANING("Width and height of the picture in pixels");
    packed_float2 half_extent MEANING("Half the length and half the width in pixels of a tessera that starts from a point");
    uint32_t columns MEANING("Texels across the picture of tesserae, each of which holds one or none");
    uint32_t rows;
    float stagger MEANING("Shift of each row along the last, in tesserae, as the solved rows hold it");
    float reach PARAMETER(parameter_unit_pixel, 0.0F, INFINITY, "Half the diagonal of the largest tessera");
    imaging_mosaic_fitting fitting;
} imaging_mosaic_laying;

typedef struct imaging_mosaic_leading {
    float line PARAMETER(parameter_unit_pixel, 0.0F, INFINITY, "Width of the line drawn between regions, whose middle a raised or raked joint follows. 0 where regions touch");
    metal_wrap_mode_code across MEANING("Periodic where regions go on over the right edge at the left one. Every other mode ends there");
    metal_wrap_mode_code down;
} imaging_mosaic_leading;

// --- [SETTING]

typedef struct imaging_mosaic_sum {
    uint32_t lanes[imaging_mosaic_lanes][2];
} imaging_mosaic_sum;

typedef struct imaging_mosaic_setting {
    packed_float4 grout MEANING("Linear color of the joint, and in alpha its share over the pieces beside it");
    float joint PARAMETER(parameter_unit_pixel, 0.0F, INFINITY, "Width of the joint between two faces, added to any joint the pattern leaves");
    float crown PARAMETER(parameter_unit_one, -2.0F, 2.0F, "Height of the middle of the joint over the faces beside it, in half widths. Below 0 it is raked out, 1 is a round lead") USUAL(-0.5F, 1.0F);
    float bevel PARAMETER(parameter_unit_pixel, 0.0F, INFINITY, "Width of the rim that falls from a face to its joint");
    float incline PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Slope of that rim where it meets the joint") USUAL(0.2F, 1.0F);
    packed_float2 lean MEANING("Slope at which every face is set, its rise to the right and down");
    float tilt PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the slope each face is set at") USUAL(0.0F, 0.3F);
    float variation PARAMETER(parameter_unit_stop, 0.0F, 4.0F, "Standard deviation of the light of one piece against the next") USUAL(0.0F, 0.3F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the faces") USUAL(0.1F, 0.6F);
    float joint_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the joint") USUAL(0.5F, 1.0F);
    float metal PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its color a face returns as a mirror does, 1 for gold leaf");
    float joint_metal PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its color the joint returns as a mirror does, 1 for lead");
    uint32_t seed MEANING("Draw of the slopes and the light");
    Sheet_light lamp MEANING("Lamp over the mosaic, all ambient for its colors alone");
} imaging_mosaic_setting;

// --- [WORK]

typedef struct imaging_mosaic_work {
    imaging_mosaic_arrangement arrangement MEANING("Read where the caller holds no pieces of their own");
    packed_float2 piece MEANING("Width and height of a piece in pixels, along its row and across it for tesserae");
    imaging_mosaic_cuts cuts;
    Stripes rows MEANING("How rows follow the form and close up over detail, and how far sizes differ from the stated one, points included. The plan fills in their spacing and pitch");
    float smoothing PARAMETER(parameter_unit_pixel, 0.0F, 1024.0F, "Size of the detail whose direction rows pass over");
    uint32_t rounds PARAMETER(parameter_unit_one, 0.0F, 32.0F, "Rounds in which tesserae settle") USUAL(0.0F, 3.0F);
    imaging_mosaic_fitting fitting;
    imaging_mosaic_leading leading MEANING("Read for a drawing");
    uint32_t points MEANING("Texels across and down the picture of points")[2];
    uint32_t numbers MEANING("Greatest number in a drawing or in pieces of the caller's own");
    imaging_mosaic_setting setting;
} imaging_mosaic_work;

typedef enum imaging_mosaic_role : uint32_t {
    imaging_mosaic_role_picture MEANING("Picture to redraw, premultiplied linear light"),
    imaging_mosaic_role_form MEANING("Direction of form as a structure tensor, in place of that of the picture"),
    imaging_mosaic_role_detail MEANING("Where tesserae shrink, weighed by the tone of the rows"),
    imaging_mosaic_role_contours MEANING("1 in red where no tessera should lie across, 0 elsewhere"),
    imaging_mosaic_role_points MEANING("A point in each texel, its place in pixels to the right and down, below 0 for none"),
    imaging_mosaic_role_drawing MEANING("Number of the region at each pixel, from 1. 0 on a drawn line and on empty ground"),
    imaging_mosaic_role_pieces MEANING("Number of the piece at each pixel and on the joint around it, from 1. 0 where there is none"),
    imaging_mosaic_role_edges MEANING(
        "Distance to the edge of that piece in pixels, below 0 in a joint of the pattern's own. Its gradient to the right and down, which fades as a piece shrinks under a pixel. The "
        "width of the joint the pattern leaves there"),
    imaging_mosaic_role_colors MEANING("Mean color of each piece, a texel for each number, row by row"),
    imaging_mosaic_role_surface MEANING("Height in pixels, its slope to the right and down, and the share the face has of the pixel"),
    imaging_mosaic_role_shown MEANING("The finished mosaic, premultiplied with the coverage of the picture")
} imaging_mosaic_role;

static_assert(sizeof(Mosaic_finish) == 16U && alignof(Mosaic_finish) == 4U);
static_assert(sizeof(Mosaic_sites) == 160U && alignof(Mosaic_sites) == 4U);
static_assert(__builtin_offsetof(Mosaic_sites, seed) == 132U);
static_assert(
    sizeof(imaging_mosaic_cuts) == 24U && sizeof(imaging_mosaic_grid) == 32U && sizeof(imaging_mosaic_fitting) == 12U && sizeof(imaging_mosaic_laying) == 44U && sizeof(imaging_mosaic_leading) == 12U);
static_assert(sizeof(imaging_mosaic_sum) == 32U && sizeof(imaging_mosaic_setting) == 68U + sizeof(Sheet_light) && alignof(imaging_mosaic_setting) == 4U);
static_assert(__builtin_offsetof(imaging_mosaic_laying, fitting) == 32U && __builtin_offsetof(imaging_mosaic_setting, lamp) == 68U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
[[gnu::nothrow]] size_t imaging_mosaic_plan(
    const imaging_mosaic_work* _Nonnull work, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#else
static inline auto mosaic_finish_reach(const Mosaic_finish finish) -> float { return 0.5F * finish.grout + metal::max(finish.bevel, finish.grout > 0.0F ? 0.5F : 0.0F); }

static inline auto cell_seam(const float2 local, const float2 period) -> float3 {
    const float2 edge = (0.5F - metal::abs(local)) * period;
    return edge.x < edge.y ? float3(edge.x, metal::sign(local.x), 0.0F) : float3(edge.y, 0.0F, metal::sign(local.y));
}

template <typename Grout>
static inline auto tiled_color(const float4 source, const float4 mean, const Grout grout, const float3 edge, const Mosaic_finish finish) -> float4 {
    const float beyond = edge.x - 0.5F * finish.grout;
    const float mortar = finish.grout > 0.0F ? metal::saturate(0.5F - beyond) : 0.0F;
    const float rim = finish.bevel > 0.0F ? 1.0F - metal::smoothstep(0.0F, finish.bevel, beyond) : 0.0F;
    const float exposure = (1.0F - mortar) * rim * metal::dot(edge.yz, float2(finish.light));
    const float3 tile = unpremultiply(mean).rgb * metal::exp2(exposure);
    const auto joint = [&] {
        const float4 pigment = grout();
        return metal::mix(tile, pigment.rgb, mortar * pigment.a);
    };
    return associated(float4(mortar > 0.0F ? joint() : tile, source.a));
}

// --- [PIECES]

struct Mosaic_piece {
    uint number;
    float distance;
    float2 slope;
    float band;

    static auto read(const metal::texture2d<uint, metal::access::read> pieces, const metal::texture2d<float, metal::access::read> edges, const uint2 at) -> Mosaic_piece {
        const float4 edge = edges.read(at);
        return {pieces.read(at).x, edge.x, edge.yz, edge.w};
    }

    auto write(const metal::texture2d<uint, metal::access::write> pieces, const metal::texture2d<float, metal::access::write> edges, const uint2 at) const -> void {
        pieces.write(uint4(number), at);
        edges.write(float4(distance, slope, band), at);
    }

    static auto visibility(const float side) -> float { return metal::smoothstep(1.0F, 2.0F, side); }
};
#endif
