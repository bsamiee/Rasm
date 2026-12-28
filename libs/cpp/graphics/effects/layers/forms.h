#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/pressing.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/imaging/warping/maps.h"
#include "graphics/shading/fields/signed_distance.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [FIGURES]

typedef struct effect_layer_bend {
    float depth MEANING("Folds by which the noise shifts them");
    float reach MEANING("Points across a feature of that noise, 0 for none");
    float turn MEANING("Place in the cycle the noise changes through, a whole number for the same shape again");
} effect_layer_bend;

typedef struct effect_layer_swell {
    packed_float2 pitch MEANING("Points from crest to crest across the folds and along them. 0 along them for long folds, 0 across for none");
    float depth MEANING("Points from trough to crest");
    float angle PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Direction across the folds") USUAL(-1.5707963F, 1.5707963F);
    packed_float2 phase MEANING("Shift across the folds and along them, in folds");
    effect_layer_bend wide;
    effect_layer_bend narrow;
    uint32_t seed;
} effect_layer_swell;

typedef struct effect_layer_brushing {
    packed_float2 pitch MEANING("Points a groove spans across and along it, equal for an even grain and 0 for none");
    float depth MEANING("Points from the mean to the highest ridge");
    float angle PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Direction across the grooves") USUAL(-1.5707963F, 1.5707963F);
    metal_octaves_parameters octaves;
    uint32_t seed;
} effect_layer_brushing;

typedef enum __attribute__((enum_extensibility(closed))) effect_layer_relief_source : uint32_t {
    effect_layer_relief_source_none,
    effect_layer_relief_source_alpha,
    effect_layer_relief_source_light,
    effect_layer_relief_source_picture
} effect_layer_relief_source;

typedef struct effect_layer_relief {
    effect_layer_relief_source source MEANING("What the height follows: the opacity of the layer, its light, or the picture beside it");
    float depth MEANING("Points of height where that is full, below 0 where it is cut in");
    float softness MEANING("Points between the reads that measure its slope, a pixel at least");
} effect_layer_relief;

typedef struct effect_layer_face {
    field_pressing pressing MEANING("Ribs, flutes and blocks, in points from the corner of the layer. The offset of drawn corners counts from the first row after the record");
    effect_layer_swell swell MEANING("Folds and waves");
    effect_layer_brushing brushing MEANING("Grooves of a brush, or grain");
    effect_layer_relief relief MEANING("Height that follows a picture");
} effect_layer_face;

static_assert(sizeof(effect_layer_swell) == 52U && alignof(effect_layer_swell) == 4U);
static_assert(sizeof(effect_layer_brushing) == 44U && alignof(effect_layer_brushing) == 4U);
static_assert(sizeof(effect_layer_relief) == 12U && alignof(effect_layer_relief) == 4U);
static_assert(sizeof(effect_layer_face) == 168U && alignof(effect_layer_face) == 8U);

// --- [OUTLINES]

typedef enum __attribute__((enum_extensibility(closed))) effect_layer_outline_source : uint32_t {
    effect_layer_outline_source_bounds,
    effect_layer_outline_source_regions,
    effect_layer_outline_source_alpha,
    effect_layer_outline_source_shape
} effect_layer_outline_source;

typedef struct effect_layer_section {
    float edge PARAMETER(parameter_unit_one, 0.6F, 32.0F, "Power by which the face falls to its rim. 1 for a straight chamfer, 2 for an arc, more for a face that stays level longer")
        USUAL(1.0F, 8.0F);
    float fillet PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Share of the fall that curves back out at its foot, 0 for none and one half for an ogee") USUAL(0.0F, 0.5F);
    float roundness PARAMETER(parameter_unit_one, 0.1F, 8.0F, "Power on the height, one half for a rim that ends upright") USUAL(0.5F, 1.0F);
} effect_layer_section;

PRESET effect_layer_section effect_layer_section_smooth = {.edge = 2.5F, .roundness = 0.5F};
PRESET effect_layer_section effect_layer_section_round = {.edge = 2.0F, .roundness = 0.5F};
PRESET effect_layer_section effect_layer_section_chamfer = {.edge = 1.0F, .roundness = 1.0F};
PRESET effect_layer_section effect_layer_section_ogee = {.edge = 2.0F, .fillet = 0.5F, .roundness = 1.0F};

typedef struct effect_layer_outline {
    effect_layer_outline_source source MEANING("Where the body ends: at the bounds of the layer, around its regions, where the layer turns clear, or on the picture of distances of the first region. "
                                               "Opacity with one region takes the distances of that opacity from the picture");
    float flow MEANING("Points over which regions run together");
    packed_float2 bezel MEANING("Points over which the edge rises at least, and share of the corner radius it follows");
    float rise MEANING("Points the face stands above its edge, below 0 where it is cut in");
    effect_layer_section section MEANING("Shape of that edge");
    float dome MEANING("Points the middle rises above the edge");
    packed_float2 center MEANING("Share of the bounds the middle sits at");
    packed_float2 stretch MEANING("Factor on each axis, for a body that squashes as it moves");
    float feather MEANING("Points over which the silhouette fades, a pixel at least");
} effect_layer_outline;

static_assert(sizeof(effect_layer_section) == 12U && alignof(effect_layer_section) == 4U);
static_assert(sizeof(effect_layer_outline) == 56U && alignof(effect_layer_outline) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
static inline float effect_layer_face_height(const effect_layer_face face) {
    const float pressed = face.pressing.pitch.x > 0.0F ? __builtin_fabsf(face.pressing.depth) : 0.0F;
    const float swollen = face.swell.pitch.x > 0.0F ? __builtin_fabsf(face.swell.depth) : 0.0F;
    const float brushed = face.brushing.pitch.x > 0.0F && face.brushing.pitch.y > 0.0F ? __builtin_fabsf(face.brushing.depth) : 0.0F;
    const float embossed = face.relief.source != effect_layer_relief_source_none ? __builtin_fabsf(face.relief.depth) : 0.0F;
    return pressed + swollen + brushed + embossed;
}
#else

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PROFILES]

struct Section_shape {
    float power;
    float fillet;
    float whole;
    float flare;
    float fall;
    float drop;

    explicit Section_shape(const effect_layer_section section)
        : power(section.edge),
          fillet(section.fillet),
          whole(1.0F - section.fillet),
          flare(safe_div(section.edge, section.fillet * (2.0F * whole + section.edge * section.fillet))),
          fall(2.0F * metal::powr(whole, 1.0F - section.edge) / (2.0F * whole + section.edge * section.fillet)),
          drop(fall * metal::powr(whole, section.edge)) {}

    auto feature() const -> float { return fillet > 0.0F ? metal::min(fillet, whole) : 1.0F; }

    auto is_side(const float x) const -> bool { return x > 0.0F && x < 1.0F; }

    auto integral(const float x) const -> float4 {
        const float place = metal::saturate(x);
        const float foot = metal::min(place, fillet);
        const float climbed = metal::max(place - fillet, 0.0F) + metal::max(x - 1.0F, 0.0F);
        const float left = metal::min(1.0F - place, whole);
        const float fallen = fall * metal::powr(left, power);
        const float flared = flare * foot * foot;
        const float area = (drop * whole - fallen * left) / (power + 1.0F);
        const float energy = (drop * drop * whole - fallen * fallen * left) / (2.0F * power + 1.0F);
        const bool curving = place < fillet;
        const float rate = curving ? 2.0F * flare * foot : power * safe_div(fallen, left);
        return float4(flared * foot / 3.0F + climbed - area, 0.2F * flared * flared * foot + climbed - 2.0F * area + energy, curving ? flared : 1.0F - fallen, is_side(x) ? rate : 0.0F);
    }

    auto steepness(const float x) const -> float {
        const float place = metal::saturate(x);
        const float foot = metal::min(place, fillet);
        const float left = metal::min(1.0F - place, whole);
        const float fallen = fall * metal::powr(left, power);
        return 4.0F / 3.0F * flare * flare * foot * foot * foot + power * power / (2.0F * power - 1.0F) * (drop * drop / whole - safe_div(fallen * fallen, left));
    }

    auto bend(const float x) const -> float {
        const float left = 1.0F - metal::saturate(x);
        const float crest = power * (1.0F - power) * safe_div(fall * metal::powr(left, power), left * left);
        return is_side(x) ? (x < fillet ? 2.0F * flare : crest) : 0.0F;
    }
};

// --- [FORMS]

struct Layer_form {
    Dual<2> front;
    Dual<2> back;

    auto depth() const -> float { return metal::max(front.value + back.value, 0.0F); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PLACES]

[[gnu::always_inline]] static inline auto layer_place(const float2 point, const float pixel) -> Place<2, 2, true> { return placed(point, metal::float2x2(pixel)); }

[[gnu::always_inline]] static inline auto turned_axes(const Place<2, 2, true>& at, const float angle) -> Place<2, 2, true> { return at.moved(at.at.template turned<2>(bearing(-angle))); }

static inline auto rounded(const Dual<2> height, const float roundness) -> Dual<2> { return roundness == 1.0F ? height : powr(max(height, 0.0F), roundness); }

// --- [FIGURES]

static inline auto raised(const field_pressing pressing, const Place<2, 2, true>& at, const device uchar* const rows) -> Dual<2> {
    const auto pressed = [&] {
        const auto axes = turned_axes(at, pressing.turn).at;
        const float2 origin = float2(pressing.origin) * rotation(pressing.turn);
        const auto stepped = [&](const int axis) { return (axes[axis] - origin[axis]).pulled_back(at.pixel); };
        const device auto* const drawn = reinterpret_cast<const device field_section_corner*>(rows + pressing.corners.offset);
        return pressing(stepped(0), stepped(1), drawn).pulled_back(metal::float2x2(1.0F / at.pixel[0].x));
    };
    return pressing.pitch.x > 0.0F && pressing.depth != 0.0F ? pressed() : Dual<2>();
}

static inline auto raised(const effect_layer_swell swell, const Place<2, 2, true>& at) -> Dual<2> {
    const auto bent = [&](const effect_layer_bend bend, const uint field) {
        const auto noise = [&] { return gradient_noise(branch(swell.seed, field)).scaled(1.0F / bend.reach).animated(bend.turn)(at) * bend.depth; };
        return bend.reach > 0.0F && bend.depth != 0.0F ? noise() : Dual<2>();
    };
    const auto folded = [&] {
        const Repeated<Profile<Sine_shape>> wave{};
        const auto axes = turned_axes(at, swell.angle).at;
        const Dual<2> across = axes[0] * (1.0F / swell.pitch.x) + swell.phase.x + bent(swell.wide, 0U) + bent(swell.narrow, 1U);
        const auto crossed = [&] {
            const Dual<2> along = axes[1] * (1.0F / swell.pitch.y) + swell.phase.y;
            return 0.5F * (at.averaged(wave, across + along) + at.averaged(wave, across - along));
        };
        return (swell.pitch.y > 0.0F ? crossed() : at.averaged(wave, across)) * swell.depth;
    };
    return swell.pitch.x > 0.0F && swell.depth != 0.0F ? folded() : Dual<2>();
}

static inline auto raised(const effect_layer_brushing brushing, const Place<2, 2, true>& at) -> Dual<2> {
    const auto grooved = [&] { return fbm(brushing.seed, brushing.octaves)(turned_axes(at, brushing.angle).scaled(1.0F / float2(brushing.pitch))) * brushing.depth; };
    return metal::all(float2(brushing.pitch) > 0.0F) && brushing.depth != 0.0F ? grooved() : Dual<2>();
}

template <typename Read>
[[gnu::always_inline]] static inline auto raised(const effect_layer_relief relief, const Place<2, 2, true>& at, const Read read) -> Dual<2> {
    const auto embossed = [&]() __attribute__((always_inline)) {
        const auto height = [&](const float2 place) { return read(relief.source, place); };
        const float2 point = at.at.value();
        const float step = metal::max(relief.softness, at.pixel[0].x);
        return Dual<2>(relief.depth * height(point), relief.depth * rise_per_texel(height, point, step));
    };
    return relief.source != effect_layer_relief_source_none && relief.depth != 0.0F ? embossed() : Dual<2>();
}

template <typename Read>
[[gnu::always_inline]] static inline auto raised(const effect_layer_face face, const Place<2, 2, true>& at, const Read read, const device uchar* const rows) -> Dual<2> {
    return raised(face.pressing, at, rows) + raised(face.swell, at) + raised(face.brushing, at) + raised(face.relief, at, read);
}

// --- [EDGES]

static inline auto beveled(const effect_layer_outline outline, const Shape_contour contour, const float corner, const Place<2, 2, true>& at) -> Dual<2> {
    const float width = metal::max(outline.bezel.x, outline.bezel.y * corner);
    const auto sloped = [&] {
        const Dual<2> inward(-contour.distance / width, -contour.slope / width);
        return rounded(at.averaged(Profile<Section_shape>{Section_shape(outline.section)}, inward), outline.section.roundness);
    };
    return (width > 0.0F && outline.rise != 0.0F ? sloped() - 1.0F : Dual<2>()) * outline.rise;
}

static inline auto domed(const effect_layer_outline outline, const float2 extent, const Place<2, 2, true>& at) -> Dual<2> {
    const auto pillowed = [&] {
        const float2 middle = float2(outline.center) * extent;
        const float2 reach = metal::max(metal::select(middle, extent - middle, at.at.value() > middle) * float2(outline.stretch), FLT_EPSILON);
        const auto level = [&](const int axis) { return max(1.0F - squared((at.at[axis] - middle[axis]) * (1.0F / reach[axis])), 0.0F); };
        return level(0) * level(1) * outline.dome;
    };
    return outline.dome != 0.0F ? pillowed() : Dual<2>();
}

template <typename Read>
[[gnu::always_inline]] static inline auto formed(const effect_layer_outline outline,
    const effect_layer_face front,
    const effect_layer_face back,
    const float thickness,
    const Shape_contour contour,
    const float corner,
    const float2 extent,
    const Place<2, 2, true>& at,
    const Read read,
    const device uchar* const rows) -> Layer_form {
    return {thickness + beveled(outline, contour, corner, at) + domed(outline, extent, at) + raised(front, at, read, rows), raised(back, at, read, rows)};
}

#endif
