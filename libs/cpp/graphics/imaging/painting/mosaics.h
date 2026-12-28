#pragma once

#include "graphics/imaging/print/sheet_light.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/light/optics.h"
#else
#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { mosaic_constant_summed, imaging_mosaic_margin = 4, imaging_mosaic_lanes = 4, imaging_mosaic_strip = 32 };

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

typedef enum __attribute__((enum_extensibility(closed))) imaging_mosaic_arrangement : uint32_t {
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

typedef struct imaging_mosaic_fitting {
    float settled PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way each round moves a tessera to the middle of the room it has");
    float fitted PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share in which it takes the size of that room, 0 to keep the size its row or point gave it");
    float slack PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Share by which it may be cut larger than its size to close a gap. What remains is mortar") USUAL(0.0F, 0.3F);
} imaging_mosaic_fitting;

typedef struct imaging_mosaic_rows {
    float stagger PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Shift of each row along the last, in tesserae") USUAL(0.0F, 0.5F);
    float turn PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction of the rows from the form, 0 along it and a quarter turn around it");
    float hand PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction the form is taken to have where nothing shows it");
    float following PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share in which rows turn along the form");
    float bordering PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Rows that run along a contour before the rest lie along the hand. 0 lets every row follow the form") USUAL(0.0F, 5.0F);
    float finest PARAMETER(parameter_unit_one, 1.0F, 16.0F, "Times smaller than stated a tessera is in full detail, and most times a tessera at a point departs from its size") USUAL(1.0F, 10.0F);
    packed_float2 crowding LANES("rows", "tesserae") PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that by which rows close up, and by which tesserae do along a row");
    packed_float4 weights PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Weights of the four channels of the picture of detail, whose sum with the ground is 1 in full detail");
    float ground PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Detail where all four channels are 0");
} imaging_mosaic_rows;

typedef struct imaging_mosaic_leading {
    float line PARAMETER(parameter_unit_short_side, 0.0F, 1.0F, "Width of the line drawn between regions, whose middle a raised or raked joint follows. 0 where regions touch") USUAL(0.0F, 0.01F);
    uint32_t across PARAMETER(parameter_unit_one, 0U, 1U, "1 where regions go on over the right edge at the left one, as those of a repeat do");
    uint32_t down PARAMETER(parameter_unit_one, 0U, 1U, "1 where they go on over the lower edge at the upper one");
} imaging_mosaic_leading;

typedef struct imaging_mosaic_laying {
    packed_float2 extent MEANING("Width and height of the whole picture in pixels");
    metal_grid_origin origin MEANING("Pixel of it at the first pixel of this part");
    packed_float2 half_extent MEANING("Half the length and half the width in pixels of a tessera that starts from a point");
    uint32_t columns MEANING("Pieces across and down a lattice, or texels of the picture of tesserae, each of which holds one or none");
    uint32_t rows;
    uint32_t stride MEANING("Texels from one place to the next in this round of the search for the nearest tessera");
    float stagger MEANING("Shift of each row along the last, in tesserae, as the solved rows hold it");
    float hand;
    float bordering;
    float contrast;
    imaging_mosaic_cuts cuts;
    imaging_mosaic_fitting fitting;
    imaging_mosaic_leading leading;
} imaging_mosaic_laying;

typedef enum __attribute__((enum_extensibility(closed))) imaging_mosaic_summed : uint32_t {
    imaging_mosaic_summed_light MEANING("The picture under each piece"),
    imaging_mosaic_summed_places MEANING("The places nearest to each tessera"),
    imaging_mosaic_summed_points MEANING("The points that lie in each texel of the tesserae")
} imaging_mosaic_summed;

typedef struct imaging_mosaic_sum {
    uint32_t lanes[imaging_mosaic_lanes][2];
} imaging_mosaic_sum;

// --- [SETTING]

typedef struct imaging_mosaic_face {
    packed_float2 lean PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Slope these faces are set at, its rise to the right and down") USUAL(-0.5F, 0.5F);
    float facing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way they turn from there to mirror the lamp to the viewer from where it hung when they were set");
    float tilt PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the slope from one face to the next") USUAL(0.0F, 0.3F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of these faces") USUAL(0.1F, 0.6F);
} imaging_mosaic_face;

typedef struct imaging_mosaic_setting {
    packed_float3 grout COLOR("Linear color of the joint");
    float covering PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that color over the pieces beside the joint, 0 for a joint in their own");
    float joint PARAMETER(parameter_unit_short_side, 0.0F, 1.0F, "Width of the joint between two faces, added to any joint the pattern leaves") USUAL(0.0F, 0.005F);
    float crown PARAMETER(parameter_unit_one, -2.0F, 2.0F, "Height of the middle of the joint over the faces beside it, in half widths. Below 0 it is raked out, 1 is a round lead") USUAL(-0.5F, 1.0F);
    float bevel PARAMETER(parameter_unit_short_side, 0.0F, 1.0F, "Width of the rim that falls from a face to its joint") USUAL(0.0F, 0.005F);
    float incline PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Slope of that rim where it meets the joint") USUAL(0.2F, 1.0F);
    float variation PARAMETER(parameter_unit_stop, 0.0F, 4.0F, "Standard deviation of the light of one piece against the next") USUAL(0.0F, 0.3F);
    float joint_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the joint") USUAL(0.5F, 1.0F);
    float joint_metal PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its color the joint returns as a mirror does, 1 for lead");
    float metal PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its color a face returns as a mirror does where no glass on hand states its own, 1 for gold leaf");
    float mingling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share in which two glasses, side by side, stand for a color between them. 0 takes the nearest glass alone");
    imaging_mosaic_face stone MEANING("How stone and clear or opaque glass are set");
    imaging_mosaic_face gold MEANING("How faces that mirror are set. One that mirrors in part lies between the two");
    packed_float3 hung LANES("right", "down", "near") PARAMETER(parameter_unit_one, -1000.0F, 1000.0F, "Where the lamp hung when the faces were set, from the middle of the picture, in shorter sides")
        USUAL(-4.0F, 4.0F);
    float distance PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Distance of the lamp from the middle of the picture in shorter sides, 0 for light as even as that of the sun") USUAL(0.0F, 4.0F);
    metal_seed_parameters seed MEANING("Draw of the slopes, the light and the mingled glasses");
    Sheet_light lamp MEANING("Lamp over the mosaic, all ambient for its colors alone");
} imaging_mosaic_setting;

// --- [WORK]

typedef struct imaging_mosaic {
    imaging_mosaic_arrangement arrangement MEANING("Read where the caller holds no pieces of their own");
    float size PARAMETER(parameter_unit_short_side, 0.0F, 8.0F, "Height of a piece, which for a tessera runs across its row") USUAL(0.001F, 0.08F);
    float proportion PARAMETER(parameter_unit_one, 0.0625F, 16.0F, "Width of a piece over that height, which for a tessera runs along its row") USUAL(0.5F, 2.0F);
    imaging_mosaic_cuts cuts;
    imaging_mosaic_rows rows MEANING("How rows follow the form and close up over detail");
    float smoothing PARAMETER(parameter_unit_short_side, 0.0F, 1.0F, "Size of the detail that neither rows nor cuts follow") USUAL(0.001F, 0.02F);
    float contrast PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Least step of lightness or color, 1 from black to white, along which tesserae are cut. 0 cuts them along drawn outlines alone")
        USUAL(0.03F, 0.2F);
    uint32_t rounds PARAMETER(parameter_unit_one, 0.0F, 32.0F, "Rounds in which tesserae settle") USUAL(0.0F, 3.0F);
    imaging_mosaic_fitting fitting;
    imaging_mosaic_leading leading MEANING("Read for a drawing");
    metal_grid_origin texels SUPPLIED("Texels across and down the picture of points, or that of tesserae laid before");
    uint32_t numbers SUPPLIED("Greatest number in a drawing or in pieces of the caller's own");
    metal_grid_origin origin SUPPLIED("Pixel of the whole picture at the first pixel of this one");
    metal_grid_origin whole SUPPLIED(
        "Pixels of the whole picture where this one is a part of it, 0 where it is all of it. A part takes the colors, and any tesserae and contours, that the whole was laid with at any size");
    imaging_mosaic_setting setting;
} imaging_mosaic;

typedef enum __attribute__((enum_extensibility(closed))) imaging_mosaic_role : uint32_t {
    imaging_mosaic_role_picture MEANING("Picture to redraw, premultiplied linear light"),
    imaging_mosaic_role_form MEANING("Direction of form as a structure tensor, in place of that of the picture"),
    imaging_mosaic_role_detail MEANING("Where tesserae shrink, weighed by the tone of the rows"),
    imaging_mosaic_role_outlines MEANING("Outlines that rows and tesserae stop at, in place of those found in the picture: red on one side and green on the other, or both on a drawn line"),
    imaging_mosaic_role_points MEANING("A point in each texel, its place in pixels to the right and down, below 0 for none"),
    imaging_mosaic_role_drawing MEANING("Number of the region at each pixel, from 1. 0 on a drawn line and on empty ground"),
    imaging_mosaic_role_glasses MEANING("The glasses on hand, a texel for each: linear color, and in alpha the share of it that the face mirrors, 1 for gold leaf"),
    imaging_mosaic_role_borders MEANING("Colors of the rows beside a contour, a texel for each row counted from it, as a glass is. The first line is for the lighter side, or the red side of an "
                                        "outline, and the second for the other"),
    imaging_mosaic_role_tesserae
    MEANING("Tesserae as they were laid, one or none in each texel: middle in shares of the picture, then half its length and width in shares of the shorter side, then its direction"),
    imaging_mosaic_role_contours MEANING("The nearest point of a contour that tesserae are cut along, in pixels of this picture, and the direction across it. 0 where there is none"),
    imaging_mosaic_role_pieces MEANING("Number of the piece at each pixel and on the joint around it, from 1. 0 where there is none"),
    imaging_mosaic_role_edges
    MEANING("Distance to the edge of that piece in pixels, below 0 in a joint of the pattern's own. Its gradient to the right and down, which fades as a piece shrinks under a pixel. The "
            "width of the joint the pattern leaves there"),
    imaging_mosaic_role_colors MEANING("Color of each piece, a texel for each number, row by row, and in alpha the share of it that the face mirrors"),
    imaging_mosaic_role_surface MEANING("Height in pixels, its slope to the right and down, and the share the face has of the pixel"),
    imaging_mosaic_role_shown MEANING("The finished mosaic, premultiplied with the coverage of the picture")
} imaging_mosaic_role;

static_assert(sizeof(Mosaic_finish) == 16U && alignof(Mosaic_finish) == 4U);
static_assert(sizeof(Mosaic_sites) == 160U && alignof(Mosaic_sites) == 4U);
static_assert(__builtin_offsetof(Mosaic_sites, seed) == 132U);
static_assert(
    sizeof(imaging_mosaic_cuts) == 24U && sizeof(imaging_mosaic_fitting) == 12U && sizeof(imaging_mosaic_leading) == 12U && sizeof(imaging_mosaic_rows) == 52U && sizeof(imaging_mosaic_sum) == 32U);
static_assert(sizeof(imaging_mosaic_laying) == 100U && alignof(imaging_mosaic_laying) == 4U && __builtin_offsetof(imaging_mosaic_laying, cuts) == 52U);
static_assert(sizeof(imaging_mosaic_face) == 20U && sizeof(imaging_mosaic_setting) == 120U + sizeof(Sheet_light) && alignof(imaging_mosaic_setting) == 4U);
static_assert(__builtin_offsetof(imaging_mosaic_setting, stone) == 52U && __builtin_offsetof(imaging_mosaic_setting, lamp) == 120U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
[[gnu::nothrow]] size_t imaging_mosaic_plan(
    const imaging_mosaic* _Nonnull mosaic, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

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

// --- [SETTING]

struct Placed_lamp {
    Sheet_light lamp;
    float light;

    [[gnu::always_inline]] static auto over(const imaging_mosaic_setting setting, const float2 place) -> Placed_lamp {
        const auto near = [&] {
            const float3 way = setting.distance * setting.lamp.direction() - float3(place, 0.0F);
            const float falloff = metal::powr(setting.distance / metal::length(way), 3.0F);
            const float light = metal::mix(falloff, 1.0F, setting.lamp.ambient);
            return Placed_lamp{with<&Sheet_light::toward, &Sheet_light::ambient>(setting.lamp, packed_float3(way), safe_div(setting.lamp.ambient, light)), light};
        };
        return setting.distance > 0.0F ? near() : Placed_lamp{setting.lamp, 1.0F};
    }

    auto operator()(const float3 color, const float2 slope, const float roughness, const float metallic) const -> float3 {
        constexpr float binder = 1.5F;
        const auto mirror = [&](const float cosine) {
            return metal::mix(float3(dielectric_fresnel(cosine, binder)), color + (1.0F - color) * metal::powr(1.0F - metal::saturate(cosine), 5.0F), metallic);
        };
        return light * ((1.0F - metallic) * lamp.shade(slope) * color + lamp.highlight(slope, roughness, mirror));
    }
};

struct Set_piece {
    imaging_mosaic_setting setting;
    Placed_lamp lit;
    float4 color;
    float roughness;
    float mortar;
    float2 face;
    float2 bed;
    float height;

    [[gnu::always_inline]] static auto of(const Mosaic_piece piece, const imaging_mosaic_setting setting, const float4 color, const float side, const float2 place) -> Set_piece {
        const imaging_mosaic_face stone = setting.stone;
        const imaging_mosaic_face gold = setting.gold;
        const float3 shares = metal::mix(float3(stone.facing, stone.tilt, stone.roughness), float3(gold.facing, gold.tilt, gold.roughness), color.a);
        const float half_joint = 0.5F * side * setting.joint;
        const float bevel = side * setting.bevel;
        const float room = half_joint + 0.5F * piece.band;
        const float from = piece.distance + 0.5F * piece.band;
        const float mortar = room > 0.0F ? metal::saturate(metal::min(0.5F, room - from) + metal::min(0.5F, room + from)) : 0.0F;
        const float across = room > 0.0F ? metal::saturate(from / room) : 1.0F;
        const float rim = bevel > 0.0F ? metal::saturate((piece.distance - half_joint) / bevel) : 1.0F;
        const float3 draws = normal_draws(int2(int(piece.number), 0), seeded(setting.seed)).xyz;
        const float2 mirroring = normal_slope(safe_normalize(float3(setting.hung) - float3(place, 0.0F)) + float3(0.0F, 0.0F, 1.0F));
        const float2 set = metal::mix(float2(stone.lean), float2(gold.lean), color.a) + shares.x * mirroring + shares.y * draws.xy;
        const float2 face = metal::saturate(metal::length(piece.slope)) * set + setting.incline * (1.0F - rim * rim * (3.0F - 2.0F * rim)) * piece.slope;
        const float raised = setting.incline * bevel * rim * (1.0F - rim * rim * (1.0F - 0.5F * rim));
        const float crowned = setting.crown * room * (1.0F - across * across);
        return {
            setting,
            Placed_lamp::over(setting, place),
            float4(metal::exp2(setting.variation * draws.z) * color.rgb, color.a),
            shares.z,
            mortar,
            face,
            -2.0F * setting.crown * across * piece.slope,
            metal::mix(raised, crowned, mortar)
        };
    }

    auto light() const -> float3 {
        const auto faced = [&] { return lit(color.rgb, face, roughness, color.a); };
        const auto bedded = [&] { return lit(metal::mix(color.rgb, float3(setting.grout), setting.covering), bed, setting.joint_roughness, setting.joint_metal); };
        return mortar <= 0.0F ? faced() : mortar >= 1.0F ? bedded() : metal::mix(faced(), bedded(), mortar);
    }
};
#endif
