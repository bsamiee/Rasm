#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/imaging/analysis/stripes.h"
#include "graphics/imaging/print/sheet_light.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/light/optics.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_mosaic_margin = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [ARRANGEMENTS]

typedef enum __attribute__((enum_extensibility(closed))) imaging_mosaic_arrangement : uint32_t {
    imaging_mosaic_arrangement_lattice MEANING("A grid, or sites scattered from one"),
    imaging_mosaic_arrangement_rows MEANING("Rows of tesserae along the form of the picture"),
    imaging_mosaic_arrangement_points MEANING("A tessera at each point the caller supplies"),
    imaging_mosaic_arrangement_drawing MEANING("The regions of a picture of numbers, as glass between leads")
} imaging_mosaic_arrangement;

typedef struct SUBJECT(pattern) imaging_mosaic_cuts {
    float scatter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its cell in which the site of a piece lies away from the middle, 0 for a regular grid");
    float exponent PARAMETER(parameter_unit_one, 0.25F, INFINITY, "Exponent of the distance that divides the ground between two sites, 2 for straight cuts") USUAL(1.0F, 4.0F);
    float wander PARAMETER(parameter_unit_one, 0.0F, 4.0F, "How far a cut strays from its course, in pieces") USUAL(0.0F, 0.3F);
    shading_random_seed seed;
} imaging_mosaic_cuts;

typedef struct SUBJECT(pattern) imaging_mosaic_fitting {
    float settled PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way each round moves a tessera to the middle of the room it has");
    float fitted PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share in which it takes the size of that room, 0 to keep the size its row or point gave it");
    float slack PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Share by which it may be cut larger than its size to close a gap. What remains is mortar") USUAL(0.0F, 0.3F);
    packed_float2 parting LANES("along", "across")
        PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Share of its size left to the mortar between it and the next in its row, and between rows, so a joint narrows with its tesserae") USUAL(0.0F, 0.7F);
} imaging_mosaic_fitting;

typedef struct SUBJECT(joints) imaging_mosaic_leading {
    float line PARAMETER(parameter_unit_short_side, 0.0F, 1.0F, "Width of the line drawn between regions, whose middle a raised or raked joint follows. 0 where regions touch") USUAL(0.0F, 0.01F);
    uint32_t across PARAMETER(parameter_unit_one, 0U, 1U, "1 where regions go on over the right edge at the left one, as those of a repeat do");
    uint32_t down PARAMETER(parameter_unit_one, 0U, 1U, "1 where they go on over the lower edge at the upper one");
} imaging_mosaic_leading;

// --- [SETTING]

typedef struct SUBJECT(light) imaging_mosaic_face {
    packed_float2 lean PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Slope these faces are set at, its rise to the right and down") USUAL(-0.5F, 0.5F);
    float facing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way they turn from there to mirror the lamp to the viewer from where it hung when they were set");
    float tilt PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the slope from one face to the next") USUAL(0.0F, 0.3F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of these faces") USUAL(0.1F, 0.6F);
} imaging_mosaic_face;

typedef struct SUBJECT(variation) imaging_mosaic_setting {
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
    shading_random_seed seed MEANING("Draw of the slopes, the light and the mingled glasses");
    imaging_sheet_light lamp MEANING("Lamp over the mosaic, all ambient for its colors alone");
} imaging_mosaic_setting;

// --- [WORK]

typedef struct SUBJECT(pattern) imaging_mosaic {
    imaging_mosaic_arrangement arrangement MEANING("Read where the caller holds no pieces of their own");
    float size PARAMETER(parameter_unit_short_side, 0.0F, 8.0F, "Height of a piece, which for a tessera runs across its row") USUAL(0.001F, 0.08F);
    float proportion PARAMETER(parameter_unit_one, 0.0625F, 16.0F, "Width of a piece over that height, which for a tessera runs along its row") USUAL(0.5F, 2.0F);
    imaging_mosaic_cuts cuts;
    imaging_rows rows MEANING("How rows lie on the form and close up over detail");
    packed_float4 detailed LANES("left", "top", "right", "bottom") PARAMETER(parameter_unit_one,
        0.0F,
        1.0F,
        "Part of the whole picture that detail is read in, in shares of its sides. Past it tesserae keep the size stated, and only here are their rows solved finer. 0 for all of it");
    imaging_course course MEANING("What rows and tesserae follow, and the outlines they are cut along");
    uint32_t rounds PARAMETER(parameter_unit_one, 0.0F, 32.0F, "Rounds in which tesserae settle") USUAL(0.0F, 3.0F);
    imaging_mosaic_fitting fitting;
    imaging_mosaic_leading leading MEANING("Read for a drawing");
    shading_kernel_origin texels SUPPLIED(
        "Texels across and down the picture of points, that of tesserae laid before, or a drawing of another size than the whole picture. For a lattice its pieces across and down, "
        "which the plan counts where this is 0. A part states those of the whole, the colors less twice imaging_mosaic_margin");
    uint32_t numbers SUPPLIED("Greatest number in a drawing or in pieces of the caller's own");
    shading_kernel_origin origin SUPPLIED("Pixel of the whole picture at the first pixel of this one");
    shading_kernel_origin whole SUPPLIED(
        "Pixels of the whole picture where this one is a part of it, 0 where it is all of it. A part takes the colors, and any tesserae, contours and drawing, that the "
        "whole was laid with at any size");
    imaging_mosaic_setting setting;
} imaging_mosaic;

typedef enum __attribute__((enum_extensibility(open))) imaging_mosaic_role : uint32_t {
    imaging_mosaic_role_picture MEANING("Picture to redraw, premultiplied linear light"),
    imaging_mosaic_role_detail MEANING("Where tesserae shrink, weighed by the tone of the rows"),
    imaging_mosaic_role_points MEANING("A point in each texel, its place in pixels to the right and down, below 0 for none"),
    imaging_mosaic_role_drawing MEANING("Number of the region at each texel of the whole drawing, from 1. 0 on a drawn line and on empty ground"),
    imaging_mosaic_role_glasses MEANING("The glasses on hand, a texel for each: linear color, and in alpha the share of it that the face mirrors, 1 for gold leaf"),
    imaging_mosaic_role_borders MEANING("Colors of the rows beside a contour, a texel for each row counted from it, as a glass is. The first line is for the lighter side, or the red side of an "
                                        "outline, and the second for the other"),
    imaging_mosaic_role_tesserae
    MEANING("Tesserae as they were laid, an imaging_site in each texel. One that is moved, turned, cut to another size or left out by hand is laid so, and its neighbors keep their cuts by it"),
    imaging_mosaic_role_contours MEANING("The nearest point of a contour that tesserae are cut along, in pixels of this picture, and the direction across it. 0 where there is none"),
    imaging_mosaic_role_pieces MEANING("Number of the piece at each pixel and on the joint around it, from 1. 0 where there is none"),
    imaging_mosaic_role_edges
    MEANING("Distance to the edge of that piece in pixels, below 0 in a joint of the pattern's own. Its gradient to the right and down, which fades as a piece shrinks under a pixel. The "
            "width of the joint the pattern leaves there"),
    imaging_mosaic_role_colors
    MEANING("Color of each piece, a texel for each number, row by row, and in alpha the share of it that the face mirrors. Below 0 in alpha the piece is left out and its bed shows"),
    imaging_mosaic_role_surface MEANING("Height in pixels, its slope to the right and down, and the share the face has of the pixel"),
    imaging_mosaic_role_shown MEANING("The finished mosaic, premultiplied with the coverage of the picture"),
    imaging_mosaic_role_rows MEANING("Rows and their waves, kept from frame to frame"),
    imaging_mosaic_role_distances MEANING("Texels of the drawing to the nearest edge of all its regions in red, below 0 inside one, and the direction out of it to the right and down in green and "
                                          "blue, as vector_picture_role_distance holds them. Where regions touch, and all over without it, an edge is found between the numbers, and one that "
                                          "slants by less than 1 in 64 wavers by up to a third of a texel"),
    imaging_mosaic_role_guides MEANING("What the rows follow, a role for each imaging_guide in its order")
} imaging_mosaic_role;

static_assert(sizeof(imaging_mosaic_cuts) == 24U && sizeof(imaging_mosaic_fitting) == 20U && sizeof(imaging_mosaic_leading) == 12U);
static_assert(sizeof(imaging_mosaic_face) == 20U && sizeof(imaging_mosaic_setting) == 120U + sizeof(imaging_sheet_light) && alignof(imaging_mosaic_setting) == 4U);
static_assert(__builtin_offsetof(imaging_mosaic_setting, stone) == 52U && __builtin_offsetof(imaging_mosaic_setting, lamp) == 120U);

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] size_t imaging_mosaic_plan(
    const imaging_mosaic* _Nonnull mosaic, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#else

// --- [TYPES] ---------------------------------------------------------------------------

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

struct Set_piece {
    float4 color;
    float4 bed_color;
    imaging_sheet_light lamp;
    float strength;
    float2 roughness;
    float2 face;
    float2 bed;
    float mortar;
    float height;

    [[gnu::always_inline]] static auto of(const Mosaic_piece piece, const imaging_mosaic_setting setting, const float4 color, const float side, const float2 place) -> Set_piece {
        const bool stands = color.a >= 0.0F;
        const float mirroring = metal::max(color.a, 0.0F);
        const float3 shares = metal::mix(float3(setting.stone.facing, setting.stone.tilt, setting.stone.roughness), float3(setting.gold.facing, setting.gold.tilt, setting.gold.roughness), mirroring);
        const float half_joint = 0.5F * side * setting.joint;
        const float bevel = side * setting.bevel;
        const float room = half_joint + 0.5F * piece.band;
        const float from = piece.distance + 0.5F * piece.band;
        const float mortar = stands ? Shape_contour{from - room, safe_normalize(piece.slope), 2.0F * room}.area() : 1.0F;
        const float across = !stands ? 0.0F : room > 0.0F ? metal::saturate(from / room) : 1.0F;
        const float rim = bevel > 0.0F ? metal::saturate((piece.distance - half_joint) / bevel) : 1.0F;
        const float3 draws = normal_draws(int2(int(piece.number), 0), seeded(setting.seed)).xyz;
        const float2 lamp_facing = normal_slope(safe_normalize(float3(setting.hung) - float3(place, 0.0F)) + float3(0.0F, 0.0F, 1.0F));
        const float2 set = metal::mix(float2(setting.stone.lean), float2(setting.gold.lean), mirroring) + shares.x * lamp_facing + shares.y * draws.xy;
        const float2 face = metal::saturate(metal::length(piece.slope)) * set + setting.incline * (1.0F - metal::smoothstep(0.0F, 1.0F, rim)) * piece.slope;
        const float raised = setting.incline * bevel * rim * (1.0F - rim * rim * (1.0F - 0.5F * rim));
        const float crowned = setting.crown * room * (1.0F - across * across);
        const float3 tinted = metal::exp2(setting.variation * draws.z) * color.rgb;
        const bool hangs = setting.distance > 0.0F;
        const float3 way = hangs ? setting.distance * setting.lamp.direction() - float3(place, 0.0F) : float3(setting.lamp.toward);
        const float strength = hangs ? metal::mix(metal::powr(setting.distance / metal::length(way), 3.0F), 1.0F, setting.lamp.ambient) : 1.0F;
        return {
            float4(tinted, mirroring),
            float4(metal::mix(tinted, float3(setting.grout), setting.covering), setting.joint_metal),
            with<&imaging_sheet_light::toward, &imaging_sheet_light::ambient>(setting.lamp, packed_float3(way), safe_div(setting.lamp.ambient, strength)),
            strength,
            float2(shares.z, setting.joint_roughness),
            face,
            -2.0F * setting.crown * across * piece.slope,
            mortar,
            metal::mix(raised, crowned, mortar)
        };
    }

    auto surface() const -> float4 { return float4(height, metal::mix(face, bed, mortar), 1.0F - mortar); }

    auto light() const -> float3 {
        constexpr float binder = 1.5F;
        const auto lit = [&](const float4 own, const float2 slope, const float rough) {
            const auto mirror = [&](const float cosine) { return metal::mix(float3(dielectric_fresnel(cosine, binder)), fresnel_schlick(cosine, own.rgb), own.a); };
            return strength * (lamp.shade(slope, 1.0F - own.a) * own.rgb + lamp.highlight(slope, rough, mirror));
        };
        const auto faced = [&] { return lit(color, face, roughness.x); };
        const auto bedded = [&] { return lit(bed_color, bed, roughness.y); };
        return mortar <= 0.0F ? faced() : mortar >= 1.0F ? bedded() : metal::mix(faced(), bedded(), mortar);
    }
};

#endif
