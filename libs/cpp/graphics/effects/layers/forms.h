#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#endif

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/primitives.h"
#include "regions.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [FIGURES]

typedef struct effect_layer_bend {
    float depth PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Folds by which the noise shifts them") USUAL(0.0F, 1.0F);
    float reach PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points across a feature of that noise, 0 for none") USUAL(0.0F, 512.0F);
    float turn PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Place in the cycle the noise changes through, a whole number for the same shape again") USUAL(0.0F, 1.0F);
} effect_layer_bend;

typedef struct effect_layer_swell {
    packed_float2 pitch PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points from crest to crest across the folds and along them. 0 along them for long folds, 0 across for none")
        USUAL(0.0F, 256.0F);
    float depth PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Points from trough to crest") USUAL(0.0F, 32.0F);
    float angle PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Direction across the folds") USUAL(-1.5707963F, 1.5707963F);
    packed_float2 phase PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Shift across the folds and along them, in folds") LANES("across", "along") USUAL(0.0F, 1.0F);
    effect_layer_bend wide;
    effect_layer_bend narrow;
    uint32_t seed;
} effect_layer_swell;

typedef struct effect_layer_brushing {
    packed_float2 pitch PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points a groove spans across and along it, equal for an even grain and 0 for none") USUAL(0.0F, 64.0F);
    float depth PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points from the mean to the highest ridge") USUAL(0.0F, 2.0F);
    float angle PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Direction across the grooves") USUAL(-1.5707963F, 1.5707963F);
    shading_octaves octaves;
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
    float depth PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Points of height where that is full, below 0 where it is cut in") USUAL(-16.0F, 16.0F);
    float softness PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points between the reads that measure its slope, a pixel at least") USUAL(0.0F, 4.0F);
} effect_layer_relief;

typedef struct effect_layer_beading {
    float size PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points across the largest drop, 0 for none") USUAL(0.0F, 64.0F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face under drops, as much under each size") USUAL(0.1F, 0.6F);
    uint32_t grades PARAMETER(parameter_unit_one, 1U, 10U, "Sizes of drops, each half as wide as the one before") USUAL(1U, 5U);
    float contact PARAMETER(parameter_unit_radian, 0.05F, 1.5F, "Angle a drop meets the face at, small where the face is wetted and wide where it is waxed") USUAL(0.5F, 1.4F);
    float evenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How close drops stand to an even lattice");
    float flow PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points of height over which drops that touch run together") USUAL(0.0F, 8.0F);
    float bare PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the body missing between the drops of its front: 0 for a body that carries drops, 1 for drops alone");
    packed_float2 passing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shares of its life in which a drop grows and dries up, 0 for drops that stand");
    float age PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a life gone by. Every drop is at a place of its own in it");
    uint32_t lives MEANING("Whole lives gone by, each with other sizes");
    uint32_t round MEANING("Lives after which the same sizes come again, 0 for never");
    uint32_t seed;
} effect_layer_beading;

typedef struct effect_layer_face {
    field_pressing pressing MEANING("Ribs, flutes and blocks, in points from the corner of the layer. The offset of drawn corners counts from the first row after the record");
    effect_layer_swell swell MEANING("Folds and waves");
    effect_layer_brushing brushing MEANING("Grooves of a brush, or grain");
    effect_layer_relief relief MEANING("Height that follows a picture");
    effect_layer_beading beading MEANING("Drops that stand on it");
} effect_layer_face;

static_assert(sizeof(effect_layer_swell) == 52U && alignof(effect_layer_swell) == 4U);
static_assert(sizeof(effect_layer_brushing) == 44U && alignof(effect_layer_brushing) == 4U);
static_assert(sizeof(effect_layer_relief) == 12U && alignof(effect_layer_relief) == 4U);
static_assert(sizeof(effect_layer_beading) == 52U && alignof(effect_layer_beading) == 4U);
static_assert(alignof(effect_layer_face) == 8U
              && sizeof(effect_layer_face) == sizeof(field_pressing) + sizeof(effect_layer_swell) + sizeof(effect_layer_brushing) + sizeof(effect_layer_relief) + sizeof(effect_layer_beading));

// --- [OUTLINES]

typedef struct effect_layer_section {
    float edge PARAMETER(parameter_unit_one, 0.6F, 32.0F, "Power by which the face falls to its rim. 1 for a straight chamfer, 2 for an arc, more for a face that stays level longer")
        USUAL(1.0F, 8.0F);
    float fillet PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Share of the fall that curves back out at its foot, 0 for none and one half for an ogee") USUAL(0.0F, 0.5F);
    float roundness PARAMETER(parameter_unit_one, 0.1F, 8.0F, "Power on the height, one half for a rim that ends upright") USUAL(0.5F, 1.0F);
} effect_layer_section;

typedef struct effect_layer_outline {
    effect_layer_outline_source source
        MEANING("Where the body ends: at the bounds of the layer, around its regions, or where the layer turns clear. Opacity with one region takes the distances of that "
                "opacity from the picture");
    float flow PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points over which regions run together") USUAL(0.0F, 32.0F);
    packed_float2 bezel PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points over which the edge rises at least, and share of the corner radius it follows") USUAL(0.0F, 24.0F);
    float rise PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Points the face stands above its edge, below 0 where it is cut in") USUAL(-32.0F, 32.0F);
    effect_layer_section section MEANING("Shape of that edge");
    float dome PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Points the middle rises above the edge") USUAL(-64.0F, 64.0F);
    packed_float2 center PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Share of the bounds of the layer, and of each of its regions, at which that middle sits") USUAL(0.0F, 1.0F);
    packed_float2 stretch PARAMETER(parameter_unit_one, 0x1p-6F, INFINITY, "Factor on each axis, for a body that squashes as it moves") USUAL(0.5F, 2.0F);
    float feather PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points over which the silhouette fades, a pixel at least") USUAL(0.0F, 16.0F);
    float growth PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Points the edge stands out of its outline, or back below 0. A noise it follows leaves the edge torn") USUAL(-8.0F, 8.0F);
    uint32_t reserved;
    field_section_corner_rows corners
        MEANING("That edge as it is drawn, by rising place, from height 0 at the outline to 1 where the face is reached, places and radii over its width, in place of the "
                "section. Fewer than 2 for the section. The offset counts from the first row after the record");
#ifdef __METAL_VERSION__
    auto over(const device effect_layer_region* const regions, const uint count, const float2 extent) const -> Layer_outline {
        return {source, flow, regions, count, float2(center) * extent, 1.0F / metal::max(float2(stretch), FLT_EPSILON), growth};
    }
#endif
} effect_layer_outline;

static_assert(sizeof(effect_layer_section) == 12U && alignof(effect_layer_section) == 4U);
static_assert(sizeof(effect_layer_outline) == 80U && alignof(effect_layer_outline) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PROFILES]

struct Rim_shape {
    effect_layer_section section;

    auto ends() const -> float2 { return float2(0.0F, 1.0F); }

    auto operator()(const float x) const -> float3 {
        const float whole = 1.0F - section.fillet;
        const float shared = 2.0F * whole + section.edge * section.fillet;
        const float flare = safe_div(section.edge, section.fillet * shared);
        const float left = metal::min(1.0F - x, whole);
        const float fallen = 2.0F * metal::powr(whole, 1.0F - section.edge) / shared * metal::powr(left, section.edge);
        const float steep = section.edge * safe_div(fallen, left);
        const float3 face = x < section.fillet ? flare * float3(x * x, 2.0F * x, 2.0F) : float3(1.0F - fallen, steep, (1.0F - section.edge) * safe_div(steep, left));
        const float level = metal::powr(metal::max(face.x, 0.0F), section.roundness);
        const float rate = section.roundness * safe_div(level, face.x);
        return float3(level, rate * face.y, rate * (face.z + (section.roundness - 1.0F) * safe_div(face.y * face.y, face.x)));
    }
};

// --- [FORMS]

struct Layer_plate {
    float2 middle;
    float2 half_size;
};

struct Layer_form {
    Dual<2> front;
    Dual<2> back;
    float shown MEANING("Share of the body that is there") = 1.0F;

    auto depth() const -> float { return metal::max(front.value + back.value, 0.0F); }
};

struct Layer_drops {
    Dual<2> height;
    float cover MEANING("Share of the face under them") = 0.0F;
    float hidden MEANING("Squared slope of those finer than a pixel") = 0.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PLACES]

[[gnu::always_inline]] static inline auto layer_place(const float2 point, const float2 pitch) -> Place<2, 2, true> { return placed(point, Dual<2>::diagonal(pitch)); }

MEANING("Slopes over a point in place of those over a pixel") [[gnu::always_inline]] static inline auto per_point(const Dual<2>& height, const Place<2, 2, true>& at) -> Dual<2> {
    return height.pulled_back(Dual<2>::diagonal(1.0F / float2(at.pixel[0].x, at.pixel[1].y)));
}

[[gnu::always_inline]] static inline auto turned_axes(const Place<2, 2, true>& at, const float angle) -> Place<2, 2, true> { return at.moved(at.at.template turned<2>(bearing(-angle))); }

// --- [FIGURES]

static inline auto raised(const field_pressing pressing, const Place<2, 2, true>& at, const device uchar* const rows) -> Dual<2> {
    const device auto* const drawn = reinterpret_cast<const device field_section_corner*>(rows + pressing.corners.offset);
    return per_point(pressing(at.at[0].pulled_back(at.pixel), at.at[1].pulled_back(at.pixel), drawn), at);
}

static inline auto raised(const effect_layer_swell swell, const Place<2, 2, true>& at) -> Dual<2> {
    const auto bent = [&](const effect_layer_bend bend, const uint field) {
        const auto noise = [&] { return perlin_noise(branch(swell.seed, field)).scaled(1.0F / bend.reach).animated(bend.turn)(at) * bend.depth; };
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
    const auto grooved = [&] { return perlin_noise(brushing.seed, brushing.octaves)(turned_axes(at, brushing.angle).scaled(1.0F / float2(brushing.pitch))) * brushing.depth; };
    return metal::all(float2(brushing.pitch) > 0.0F) && brushing.depth != 0.0F ? grooved() : Dual<2>();
}

template <typename Read>
static inline auto raised(const effect_layer_relief relief, const Place<2, 2, true>& at, const Read& read) -> Dual<2> {
    const auto embossed = [&]() {
        const auto height = [&](const float2 place) { return read(relief.source, place); };
        const float2 point = at.at.value();
        const float2 step = metal::max(float2(relief.softness), float2(at.pixel[0].x, at.pixel[1].y));
        const float2 diagonal(1.0F, -1.0F);
        const float2 straight = 2.0F * central_difference(height, point, step);
        const float2 slanted = height(point + step) - height(point - step) + diagonal * (height(point + step * diagonal) - height(point - step * diagonal));
        return Dual<2>(relief.depth * height(point), relief.depth * (straight + slanted) / (8.0F * step));
    };
    return relief.source != effect_layer_relief_source_none && relief.depth != 0.0F ? embossed() : Dual<2>();
}

static inline auto beaded(const effect_layer_beading beading, const Place<2, 2, true>& at) -> Layer_drops {
    constexpr float least = 0.5F;
    constexpr float mean_square = (1.0F + least + least * least) / 3.0F;
    const auto strewn = [&] {
        const Cap_shape cap = Cap_shape::meeting(beading.contact);
        const uint grades = metal::max(beading.grades, 1U);
        const float share = beading.share / float(grades);
        const auto joined = [&](const Dual<2>& first, const Dual<2>& second) { return smooth_maximum(first, second, metal::min3(beading.flow, first.value, second.value)); };
        const auto stood = [&](const Layer_drops drawn, const Boolean_element<2>& place) {
            const float lived = beading.age + place.draw.w;
            const float gone = metal::fract(lived);
            const uint life = beading.lives + uint(lived);
            const float2 passed = metal::saturate(safe_div(float2(gone, 1.0F - gone), float2(beading.passing), float2(1.0F)));
            const float half_width = place.radius * metal::min(passed.x, passed.y) * metal::mix(least, 1.0F, unit_draws(pcg(place.words + (beading.round > 0U ? life % beading.round : life))).x);
            const auto grown = [&] {
                const auto lying = place.local * (place.radius / half_width);
                const float cover = shape_coverage(sqrt(length_squared(lying)) - 1.0F).value;
                const Dual<2> inside = 1.0F - length_squared(lying * metal::rsqrt(metal::max(metal::length_squared(lying.value()), 1.0F)));
                const Dual<2> height = mix(Dual<2>(), cap(inside) * half_width, Dual<2>(cover, 0.0F, metal::float2x2(0.0F), cover * (1.0F - cover)));
                return Layer_drops{joined(drawn.height, height), metal::max(drawn.cover, cover)};
            };
            return half_width > 0.0F ? grown() : drawn;
        };
        const auto laid = [&](const Layer_drops& held, const Layer_drops drawn, const Boolean_level sieve) {
            const float cover = metal::mix(share, drawn.cover, sieve.seen);
            return Layer_drops{joined(held.height, drawn.height * sieve.seen), held.cover + cover - held.cover * cover, held.hidden + share * sieve.hidden() * cap.steepness()};
        };
        const Layer_drops found =
            boolean_fold<2, 128U>(Boolean_model{.share = beading.share / mean_square, .size = beading.size, .levels = grades, .staggered = true, .scatter = 1.0F - beading.evenness},
                at.at.value(),
                at.pixel,
                beading.seed,
                Layer_drops{},
                stood,
                laid);
        return Layer_drops{per_point(found.height, at) + Dual<2>(0.0F, 0.0F, metal::float2x2(0.0F), 0.0F, found.hidden), found.cover};
    };
    return beading.size > 0.0F && beading.share > 0.0F ? strewn() : Layer_drops{};
}

template <typename Read>
[[gnu::noinline]] static inline auto raised(const thread effect_layer_face& face, const Place<2, 2, true>& at, const Read& read, const device uchar* const rows) -> Dual<2> {
    return raised(face.pressing, at, rows) + raised(face.swell, at) + raised(face.brushing, at) + raised(face.relief, at, read);
}

// --- [EDGES]

static inline auto beveled(const effect_layer_outline& outline, const Shape_contour contour, const float corner, const Place<2, 2, true>& at, const device uchar* const rows) -> Dual<2> {
    const float width = metal::max(outline.bezel.x, outline.bezel.y * corner);
    const auto sloped = [&] {
        const Dual<2> inward(-contour.distance / width, -contour.slope / width);
        const auto drawn = [&] {
            const device auto* const listed = reinterpret_cast<const device field_section_corner*>(rows + outline.corners.offset);
            const float risen = metal::abs(outline.rise) / width;
            const auto corners = [=](const uint index) -> field_section_corner {
                const field_section_corner own = listed[index];
                return {own.place, own.height * risen, own.radius};
            };
            return at.averaged(drawn_section(corners, outline.corners.count, 0.0F), inward) * (1.0F / risen);
        };
        return outline.corners.count > 1U ? drawn() : at.averaged(Sampled_section<Rim_shape>{{outline.section}}, inward);
    };
    return (width > 0.0F && outline.rise != 0.0F ? sloped() - 1.0F : Dual<2>()) * outline.rise;
}

static inline auto domed(const effect_layer_outline outline, const Layer_plate plate, const Place<2, 2, true>& at) -> Dual<2> {
    const auto pillowed = [&] {
        const float2 shift = (2.0F * float2(outline.center) - 1.0F) * plate.half_size;
        const float2 middle = plate.middle + shift;
        const float2 reach = metal::max((plate.half_size + metal::select(shift, -shift, at.at.value() > middle)) * float2(outline.stretch), FLT_EPSILON);
        const auto level = [&](const int axis) { return max(1.0F - squared((at.at[axis] - middle[axis]) * (1.0F / reach[axis])), 0.0F); };
        return level(0) * level(1) * outline.dome;
    };
    return outline.dome != 0.0F ? pillowed() : Dual<2>();
}

template <typename Read>
static inline auto formed(const thread effect_layer_outline& outline,
    const thread effect_layer_face& front,
    const thread effect_layer_face& back,
    const float thickness,
    const Shape_contour contour,
    const float corner,
    const Layer_plate plate,
    const Place<2, 2, true>& at,
    const Read& read,
    const device uchar* const rows) -> Layer_form {
    const Layer_drops drops = beaded(front.beading, at);
    return {
        thickness + beveled(outline, contour, corner, at, rows) + domed(outline, plate, at) + raised(front, at, read, rows) + drops.height,
        raised(back, at, read, rows) + beaded(back.beading, at).height,
        1.0F - front.beading.bare * (1.0F - drops.cover)
    };
}

#endif
