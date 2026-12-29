#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/breakage/fractures.h"
#include "graphics/materials/slots.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"
#include "lanes.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_track_crossings = 8, material_track_steps = 16 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(form) material_silhouette_part {
    packed_float2 near PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Middle of its near end, to the right and ahead of the middle of the outline, over the length of the outline");
    packed_float2 far PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Middle of its far end");
    float breadth PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Breadth at the near end over that length, 0 for no part");
    float taper PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Breadth at the far end over the near one, 0 for a point");
    float load PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth it presses over the depth of the part that presses deepest");
    uint32_t reserved;
} material_silhouette_part;

static_assert(sizeof(material_silhouette_part) == 32U);

ROWS(material_silhouette_part);

typedef struct SUBJECT(form) material_silhouette {
    material_silhouette_part_rows parts MEANING("Rounded bars that make up the outline in any order, as heel, arch and ball, two claws, or a pad and four toes");
    material_guide drawn MEANING("Where no bars do, what draws the outline, as a stroke, a shape or a picture of distances: meters from its edge, below 0 inside. The extent of the field is the page "
                                 "it is drawn on, its front up");
    float joining PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Distance over which two parts run together, over the length of the outline") USUAL(0.0F, 0.15F);
    float crown PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth lost toward the rim, 0 for a flat face and 1 for a round one") USUAL(0.0F, 1.0F);
#ifdef __METAL_VERSION__
    struct Station {
        Dual<2> along MEANING("Meters around the outline, from the right of its middle");
        float pitch MEANING("Distance between members of a row that closes around it");
    };

    static auto page(const Dual_vector<2, 2>& place, const float scale) -> Surface_location { return Surface_location::of(Dual_vector<3, 2>{{{place[0] * scale, place[1] * -scale, 0.0F}}}); }

    auto stated() const -> bool { return parts.count > 0U || drawn.field != 0U; }

    auto operator()(const Dual_vector<2, 2>& place, const float size) const -> struct Outline_sample;

    auto measured(const float size) const -> struct Outline_measure;

    auto around(const Dual_vector<2, 2>& place, const Dual<2>& edge, const float2 size, const float pitch) const -> Station;
#endif
} material_silhouette;

typedef struct SUBJECT(relief) material_tread {
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth of the gaps, 0 for a plain face") USUAL(0.001F, 0.04F);
    float draft PARAMETER(parameter_unit_meter, 0.00001F, 0.05F, "Width of the sloping side of a gap");
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between grooves that run along the face, 0 for none") USUAL(0.01F, 0.12F);
    packed_float2 width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Widths those grooves alternate between") USUAL(0.002F, 0.015F);
    float period PARAMETER(parameter_unit_meter, 0.001F, 1.0F, "Length of a zigzag");
    float swing PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Largest departure of a zigzag from its line, 0 for a straight groove");
    float notch PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the slot cut outward at each corner of a zigzag, 0 for none");
    float notch_length PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Length of that slot past the groove");
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Distance between the bars that press, 0 for ribs that run on") USUAL(0.01F, 0.2F);
    float land PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that distance a bar takes") USUAL(0.25F, 0.7F);
    float lean PARAMETER(parameter_unit_radian, 0.0F, 1.4F, "Turn of a bar from straight across, both halves trailing from the middle") USUAL(0.0F, 0.8F);
    float sweep PARAMETER(parameter_unit_per_meter, -20.0F, 20.0F, "Growth of the sine of that turn for each meter outward, as a curved lug has it, 0 for a straight bar") USUAL(0.0F, 2.0F);
    float inset PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from the middle at which every other bar begins, 0 where all are as long") USUAL(0.0F, 0.15F);
    float overlap PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance a bar runs on past the middle, between those of the other half") USUAL(0.0F, 0.06F);
    float stagger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift of one half against the other over the distance between bars");
#ifdef __METAL_VERSION__
    struct Gap {
        Dual<2> beside MEANING("Meters outside the nearest gap") = FLT_MAX;
        Dual<2> share MEANING("Share of the depth cut here") = 0.0F;
    };

    auto cut(const Dual<2> along, const Dual<2> across) const -> Gap;
#endif
} material_tread;

typedef struct ROLE(finish, 0.2F) SUBJECT(relief) material_tread_face {
    material_tread tread MEANING("Grooves and bars of a tire, a sole or a mat. A second one turned across the first cuts its sipes, only as far as they reach below its grooves");
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the face rolls in");
    float bar_height PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Rise of the floor of a groove at a wear bar, which comes flush once the face is worn down to it, 0 for none") USUAL(0.0016F, 0.0032F);
    float bar_length PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length of a wear bar along its groove") USUAL(0.005F, 0.015F);
    float bar_spacing PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance around the tire between wear bars") USUAL(0.15F, 0.35F);
    STAGE
} material_tread_face;

typedef struct SUBJECT(form) material_bearing {
    float pressure PARAMETER(parameter_unit_pascal, 0.0F, 1.0e10F, "Pressure that sinks a foot one centimeter into the ground while loose and dry, 0 for ground nothing marks")
        USUAL(5000.0F, 2000000.0F);
    float stiffening PARAMETER(parameter_unit_one, 0.05F, 4.0F, "Exponent of pressure against depth, near 1 for dry sand and near 0.2 for wet clay that keeps giving") USUAL(0.2F, 1.2F);
    float softening PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Fall of the logarithm of that pressure as water fills the pores") USUAL(0.0F, 6.0F);
    float packing PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Rise of the logarithm of that pressure once traffic packed the ground") USUAL(0.0F, 3.0F);
    float recovery PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the depth that springs back once the load is gone, 0 for mud and near 1 for rubber") USUAL(0.0F, 0.98F);
    float firm PARAMETER(parameter_unit_meter,
        0.0F,
        10.0F,
        "Depth down to a firm base nothing sinks into. At 0 loose matter gives as far as its air and its water let it on the ground it was laid on, and other ground has no such base")
        USUAL(0.02F, 0.3F);
    float repose PARAMETER(parameter_unit_radian, 0.0F, 1.4F, "Steepest slope loose dry grains rest at") USUAL(0.52F, 0.79F);
    float standing PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Height of an upright wall the ground holds at its best moisture") USUAL(0.0F, 1.0F);
    float binding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that height it holds once dry, 0 for clean sand and 1 for clay");
    float heave PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pressed volume that rises beside a mark, the rest packing under it") USUAL(0.0F, 0.6F);
    float crumb PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Size of the crumbs an edge breaks into") USUAL(0.0F, 0.01F);
#ifdef __METAL_VERSION__
    struct Section {
        Dual<2> depth;
        Dual<2> wall MEANING("Slope its walls stand at");
        Dual<2> rim MEANING("Height the ground pushed up beside it stands at its edge") = 0.0F;
        float spill MEANING("Slope that ground falls away at") = 1.0F;

        auto reach() const -> float { return safe_div(-metal::log(unseen_energy) * rim.value, spill); }

        auto over(const struct Impression& before, const Dual<2>& edge, const Dual<2>& kept, const Dual<2>& rest) const -> struct Impression;

        auto mean(const struct Outline_measure outline) const -> float2;
    };

    static constexpr constant float hardness_growth = 30.0F;
    static constexpr constant float strewn MEANING("Farthest the edge of a print crumbles past its outline, over the size of a crumb") = 1.5F;
    static constexpr constant float loosest_packing MEANING("Share of air between grains poured as loose as they stay up. Matter with more of it is bonded, and packs down to it under a load") = 0.45F;

    MEANING("The same ground as it lies there, its strength taken from what is there where none is stated, and firm under what lies loose") auto lying(
        const Surface_state& held, const Dual<2>& damp) const -> struct material_bearing;

    auto under(const float load, const float breadth, const Dual<2>& damp, const Dual<2>& packed) const -> Section;
#endif
} material_bearing;

typedef struct SUBJECT(form) material_indenter {
    material_silhouette outline MEANING("Outline of a right foot, a hoof, a paw or a stamp, seen from above. The page of the face where none is stated");
    material_guide face MEANING("Height of its face above its lowest point in meters, as a seal, a coin, a leaf or the palm of a hand in a picture, on a page of its own with the front up");
    material_tread tread MEANING("Bars and grooves of a sole or a tire");
    material_tread rim MEANING("Lugs that go round its outline, their pitch taken along the edge so that they close");
    float rim_width PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance in from that edge those lugs reach, 0 where the bars of the middle run out to it") USUAL(0.0F, 0.02F);
    float length PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length of it, its outline and its face drawn to that length, 0 for a wheel, a roller or a tooth that runs on") USUAL(0.0F, 0.32F);
    float width PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Breadth of what runs on") USUAL(0.015F, 0.7F);
    float pressure PARAMETER(parameter_unit_pascal, 0.0F, 1.0e10F, "Pressure under the part that presses deepest") USUAL(20000.0F, 700000.0F);
#ifdef __METAL_VERSION__
    auto active() const -> bool { return pressure * metal::max(length, width) > 0.0F; }

    auto rolling() const -> bool { return length <= 0.0F; }

    MEANING("Meters of relief it wants evened out under it, to rest on what the stages before left") auto spanned() const -> float { return active() ? rolling() ? width : length : 0.0F; }

    auto page() const -> float2 { return float2(face.extent) * (rolling() ? 1.0F : safe_div(length, face.extent.y)); }

    auto measured() const -> struct Outline_measure;

    template <typename Level>
    auto pressed(const struct Impression& before, const struct Bearing_ground& ground, const Dual_vector<2, 2>& place, const float2 ahead, const float load, const uint name, const Level level) const
        -> struct Impression;
#endif
} material_indenter;

typedef struct ROLE(wear, 1.5F) SUBJECT(relief) material_tracks {
    material_lanes lanes MEANING("Ways taken, their gauge the track of an axle or the distance between left and right prints. The teeth of a rake are lanes close together");
    material_indenter indenter MEANING("Right foot, hoof, paw, wheel or tooth that presses");
    float stride PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between two prints of one foot") USUAL(0.2F, 1.6F);
    float splay PARAMETER(parameter_unit_radian, -1.5708F, 1.5708F, "Turn of a foot out from the way it walks") USUAL(0.0F, 0.2F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of the pressure between steps and between wheels") USUAL(0.0F, 0.4F);
    float passes PARAMETER(parameter_unit_one, 0.0F, 100000000.0F, "Times each way was taken, a later pass sinking less than the first") USUAL(1.0F, 1000.0F);
    float disorder PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Largest turn of a crossing from the direction of its ways");
    uint32_t crossings PARAMETER(parameter_unit_one, 0, material_track_crossings, "Times the ground was crossed, the first on the ways stated and each other on ways of its own");
    float wetness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pores water filled as they passed, where the ground was wetter then than now");
    material_bearing strength MEANING("Strength of what they press into, taken from its hardness, its water and the air of what lies loose where no pressure is stated, so tracks meet snow, clay or "
                                      "bare stone as each lies there");
    material_shrinkage breaking MEANING("How plates that had dried, or a crust of the depth stated, break under them");
    STAGE
} material_tracks;

typedef struct SUBJECT(relief) material_imprint {
    material_indenter indenter;
    packed_float2 place PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Where its middle came down, to the right and down");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction its front points in, or a wheel or a roller runs in");
    float load PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Pressure over the usual one of what presses") USUAL(0.5F, 3.0F);
    uint32_t mirrored PARAMETER(parameter_unit_one, 0, 1, "1 for its mirror image, as a left hand of a right one");
} material_imprint;

ROWS(material_imprint);

typedef struct ROLE(finish, 0.4F) SUBJECT(relief) material_imprints {
    material_imprint_rows marks MEANING("What was pressed in, in the order it was done, each meeting the ground as the ones before it left it");
    material_bearing strength MEANING("Strength of what they press into, taken from its hardness, its water and the air of what lies loose where no pressure is stated, so tracks meet snow, clay or "
                                      "bare stone as each lies there");
    material_shrinkage breaking MEANING("How plates that had dried, or a crust of the depth stated, break under them");
    float wetness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pores water filled as they pressed, where the ground was wetter then than now");
    uint32_t seed SEED("Draw of the crumbs");
    STAGE
} material_imprints;

#ifdef __METAL_VERSION__

struct Outline_sample {
    Dual<2> edge MEANING("Meters outside the outline");
    Dual<2> load MEANING("Depth it presses here over the depth of the part that presses deepest");
    Dual<2> radius MEANING("Meters from the edge to the middle of the part");

    [[gnu::always_inline]] auto joined(const Outline_sample& next, const float reach) const -> Outline_sample {
        return by_reference([&]() __attribute__((always_inline)) -> Outline_sample {
            constexpr float settled = 16.0F;
            const float rounding = 0.25F * reach;
            const auto run_together = [&]() __attribute__((always_inline)) {
                const Dual<2> share = 1.0F / (1.0F + exp((next.edge - edge) * (1.0F / rounding)));
                return Outline_sample{-exponential_maximum(-edge, -next.edge, rounding), mix(load, next.load, share), mix(radius, next.radius, share)};
            };
            const auto nearer = [&]() __attribute__((always_inline)) { return next.edge.value < edge.value ? next : *this; };
            return metal::abs(edge.value - next.edge.value) < settled * rounding ? run_together() : nearer();
        });
    }
};

struct Outline_measure {
    float area MEANING("Square meters it covers, or square meters for each meter run") = 0.0F;
    float girth MEANING("Meters around it, or edges for each meter run") = 0.0F;
    float reach MEANING("Meters from its middle to the farthest place on its edge") = 0.0F;
    float breadth MEANING("Meters across it, which carry its load") = 0.0F;
};

struct Bearing_ground {
    material_bearing strength;
    Dual<2> damp;
    Surface_location at;
    float2 convexity MEANING("Of the body it lies on, over the reach of what presses");
    Outline_measure print MEANING("Of what presses");
};

struct Snowpack {
    static constexpr constant float thinnest MEANING("Meters of snow too thin to tell from none") = 3.0e-4F;

    Dual<2> depth MEANING("Meters of snow over the firm ground, leaves and grit on it and in it left out");
    float unevenness MEANING("Variance of that depth over the texel");
    Dual<2> pressed MEANING("Meters feet and wheels brought it down");
    Dual<2> ice MEANING("Share of it that is ice. Feet pack it no closer than loose grains lie, and press what is closer aside");

    [[gnu::always_inline]] static auto of(const Surface_state& held, const Dual<2>& top) -> Snowpack {
        constexpr float packed = 1.0F - material_bearing::loosest_packing;
        const Dual<2> fallen = abs(held.ice.field());
        const Dual<2> trodden = held.ice.value > 0.0F ? held.recess : Dual<2>();
        const Dual<2> lying = fallen.value > 0.0F ? max(added(top, -held.bed, -1.0F) - held.overburden.field(), 0.0F) : Dual<2>();
        const Dual<2> depth = lying.without_unresolved_variance();
        return depth.value > 0.0F ? Snowpack{depth, lying.variance, trodden, min(fallen * (1.0F + trodden / depth), max(fallen, packed))} : Snowpack{};
    }

    MEANING("Ice share of all that lies once so much more of that share lies on it") auto joined(const Dual<2>& more, const float share) const -> Dual<2> {
        return (ice * depth + more * share) / (depth + more + pressed);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SILHOUETTE]

[[gnu::always_inline]] inline auto material_silhouette::operator()(const Dual_vector<2, 2>& place, const float size) const -> Outline_sample {
    const auto barred = [&](const material_silhouette_part part) __attribute__((always_inline)) {
        const float2 start = float2(part.near) * size;
        const float2 run = float2(part.far) * size - start;
        const float square = metal::length_squared(run);
        const auto from = place - start;
        const Dual<2> along = square > 0.0F ? saturate(dot(from, run) / square) : Dual<2>();
        const Dual<2> radius = (along * (part.taper - 1.0F) + 1.0F) * (0.5F * part.breadth * size);
        return Outline_sample{length(from[0] - along * run.x, from[1] - along * run.y) - radius, part.load, radius};
    };
    const auto traced = [&]() __attribute__((always_inline)) {
        const float2 sides(drawn.extent);
        const float scale = safe_div(size, sides.y, 1.0F);
        return Outline_sample{drawn.edge(page(place, 1.0F / scale)) * scale, 1.0F, 0.5F * scale * metal::min(sides.x, sides.y)};
    };
    const Outline_sample clear{INFINITY, 0.0F, 0.0F};
    const auto gathered = [&]() __attribute__((always_inline)) {
        return fold(Steps<field_rows_limit>(parts.count), clear, [&](const uint index, const Outline_sample& held) __attribute__((always_inline)) {
            const material_silhouette_part part = parts.first[index];
            return part.breadth > 0.0F ? held.joined(barred(part), joining * size) : held;
        });
    };
    return parts.count > 0U ? gathered() : drawn.field != 0U ? traced() : clear;
}

inline auto material_silhouette::measured(const float size) const -> Outline_measure {
    const auto barred = [&](const uint index, const Outline_measure held) {
        const material_silhouette_part part = parts.first[index];
        const float2 radii = 0.5F * part.breadth * size * float2(1.0F, part.taper);
        const float run = metal::distance(float2(part.near), float2(part.far)) * size;
        const float farthest = metal::max(metal::length(float2(part.near)) * size + radii.x, metal::length(float2(part.far)) * size + radii.y);
        return Outline_measure{
            held.area + 0.5F * M_PI_F * metal::length_squared(radii) + run * (radii.x + radii.y),
            held.girth + M_PI_F * (radii.x + radii.y) + 2.0F * run,
            metal::max(held.reach, float(part.breadth > 0.0F) * farthest),
            0.0F
        };
    };
    const auto traced = [&] {
        constexpr uint side = 4U;
        const float2 sides = float2(drawn.extent) * safe_div(size, drawn.extent.y);
        const float2 cell = sides / float(side);
        return fold(Steps<side * side>(), Outline_measure{.reach = 0.5F * metal::length(sides)}, [&](const uint index, const Outline_measure held) {
            const float2 middle = (float2(index % side, index / side) + 0.5F) * cell - 0.5F * sides;
            const Dual_vector<2, 2> place{{{Dual<2>(middle.x, float2(cell.x, 0.0F)), Dual<2>(middle.y, float2(0.0F, cell.y))}}};
            const Dual<2> covered = shape_coverage((*this)(place, size).edge);
            const float area = cell.x * cell.y;
            return with<&Outline_measure::area, &Outline_measure::girth>(held, held.area + covered.value * area, held.girth + metal::length(covered.slope / cell) * area);
        });
    };
    const Outline_measure whole = parts.count > 0U ? fold(Steps<field_rows_limit>(parts.count), Outline_measure{}, barred) : drawn.field != 0U ? traced() : Outline_measure{};
    return with<&Outline_measure::breadth>(whole, metal::sqrt(whole.area));
}

inline auto material_silhouette::around(const Dual_vector<2, 2>& place, const Dual<2>& edge, const float2 size, const float pitch) const -> Station {
    constexpr uint strides = 192U;
    constexpr uint settling = 3U;
    constexpr float farthest MEANING("Longest way round it follows, over the length of the outline") = 8.0F;
    constexpr float step = 1.0e-4F;
    constexpr float grazing = 0.25F;

    struct Walk {
        float2 from;
        float2 way MEANING("Direction round the outline there");
        float walked = 0.0F;
        float nearest = INFINITY;
        float passed MEANING("Meters walked up to the place") = 0.0F;
        bool round = false;
    };

    const auto sloped = [&](const float2 at) -> float3 {
        const Dual<2> beside = (*this)(Dual_vector<2, 2>{{{Dual<2>(at.x, float2(step, 0.0F)), Dual<2>(at.y, float2(0.0F, step))}}}, size.y).edge;
        return float3(beside.value, beside.slope / step);
    };
    const float2 right = place[0].slope;
    const float2 ahead = place[1].slope;
    const float2 outward =
        safe_normalize(float2(edge.slope.x * ahead.y - edge.slope.y * ahead.x, edge.slope.y * right.x - edge.slope.x * right.y) * metal::sign(right.x * ahead.y - right.y * ahead.x));
    const float2 foot = place.value() - outward * edge.value;
    const float2 start = fold(Steps<settling>(), float2(0.5F * size.x, 0.0F), [&](const uint, const float2 held) {
        const float3 beside = sloped(held);
        return held - float2(beside.x / metal::max(beside.y, grazing), 0.0F);
    });
    const float stride = farthest * metal::max(size.x, size.y) / float(strides);
    const float2 leaving = safe_normalize(sloped(start).yz);
    const auto stepped = [&](const uint index, const Walk held) -> Walk {
        const float2 onward = held.from + held.way * stride;
        const float3 beside = sloped(onward);
        const float2 out = safe_normalize(beside.yz);
        const float2 settled = onward - out * (beside.x / metal::max(metal::length(beside.yz), grazing));
        const bool home = index > 2U && metal::distance(settled, start) < 0.75F * stride;
        const float2 to = home ? start : settled;
        const float chord = metal::distance(to, held.from);
        const float along = metal::clamp(safe_div(metal::dot(foot - held.from, to - held.from), chord), 0.0F, chord);
        const float away = metal::distance(foot, held.from + (to - held.from) * safe_div(along, chord));
        const bool nearer = away < held.nearest;
        return {to, float2(-out.y, out.x), held.walked + chord, nearer ? away : held.nearest, nearer ? held.walked + along : held.passed, home};
    };
    const Walk walk = fold(Steps<strides>(), Walk{.from = start, .way = float2(-leaving.y, leaving.x)}, stepped, [](const Walk held) { return !held.round; });
    const float2 girth(walk.walked, walk.passed);
    return {Dual<2>(girth.y, ahead * outward.x - right * outward.y), girth.x / metal::max(metal::rint(girth.x / pitch), 1.0F)};
}

// --- [TREAD]

inline auto material_tread::cut(const Dual<2> along, const Dual<2> across) const -> Gap {
    const float pixel = metal::max(metal::length(along.slope), metal::length(across.slope));
    const auto grooved = [&]() -> Gap {
        const Dual<2> phase = along * safe_div(2.0F, period);
        const float corner = metal::rint(phase.value);
        const float outward = swing > 0.0F ? 4.0F * metal::fract(0.5F * corner) - 1.0F : 1.0F;
        const Dual<2> run = swing > 0.0F ? abs(phase - corner) : Dual<2>(1.0F);
        const Dual<2> strayed = across - (1.0F - run * 2.0F) * (outward * swing);
        const float upright = swing > 0.0F ? metal::rsqrt(1.0F + 16.0F * swing * swing / (period * period)) : 1.0F;
        const float line = metal::floor(strayed.value / spacing);
        const float half_width = 0.5F * width[int(line) & 1];
        const Dual<2> from = (strayed - (line + 0.5F) * spacing) * (upright * outward);
        const Dual<2> slot = max(run * (0.5F * period) - 0.5F * notch, max(from - (half_width + notch_length), -from));
        const Dual<2> edge = abs(from) - half_width;
        const float mean = metal::min(0.5F * (width[0] + width[1]) / spacing, 1.0F);
        return {notch > 0.0F ? min(edge, slot) : edge, mean};
    };
    const auto barred = [&]() -> Gap {
        constexpr float steepest = 0.95F;
        const float2 middle = bearing(lean);
        const auto profile_at = [&](const float side) __attribute__((always_inline)) {
            const Dual<2> outward = across * side;
            const Dual<2> sine = max(min(outward * sweep + middle.y, steepest), -steepest);
            const Dual<2> cosine = sqrt(1.0F - squared(sine));
            const Dual<2> trailing = (along + outward * (sine + middle.y) / (cosine + middle.x)) / pitch + (side < 0.0F ? stagger : 0.0F);
            const float number = metal::rint(trailing.value);
            const float begins = inset > 0.0F && (int(number) & 1) != 0 ? inset : -metal::max(overlap, draft);
            return min((0.5F * land - abs(trailing - number)) * pitch * cosine, outward - begins);
        };
        return {max(profile_at(1.0F), profile_at(-1.0F)), 1.0F - land};
    };
    const Gap lengthwise = spacing > 0.0F ? grooved() : Gap{};
    const Gap crosswise = pitch > 0.0F ? barred() : Gap{};
    const Dual<2> beside = min(lengthwise.beside, crosswise.beside);
    const float finest = metal::min(spacing > 0.0F ? spacing : FLT_MAX, pitch > 0.0F ? pitch : FLT_MAX);
    const Dual<2> mean = 1.0F - (1.0F - lengthwise.share) * (1.0F - crosswise.share);
    const auto unseen = [&](const Dual<2>& crossed, const float distance) {
        return distance > 0.0F ? unresolved_slopes(crossed, 2.0F / (draft * distance), frequency_clamp(metal::length(crossed.slope) / distance)) : Dual<2>();
    };
    return {beside, mix(mean, shape_coverage(beside, draft), frequency_clamp(pixel / finest)) + unseen(along, pitch) + unseen(across, spacing)};
}

[[gnu::always_inline]] inline auto material_tread_face::operator()(const Surface_state held) const -> Surface_state {
    const auto molded = [&]() __attribute__((always_inline)) {
        const float grooves = tread.width[0] != tread.width[1] ? 2.0F : 1.0F;
        const float bent = tread.spacing > 0.0F && tread.swing + tread.notch > 0.0F ? tread.period : 0.0F;
        const float longest = metal::max(tread.inset > 0.0F ? 2.0F * tread.pitch : tread.pitch, bent);
        const Repeating_guide face = straight_guide(held.site, turn, float2(longest, grooves * tread.spacing), held.period);
        const auto shared = [&](const float length) { return length > 0.0F ? face.step.x / metal::rint(longest / length) : length; };
        const auto made = with<&material_tread::spacing, &material_tread::period, &material_tread::pitch>(tread, face.step.y / grooves, bent > 0.0F ? shared(bent) : tread.period, shared(tread.pitch));
        const auto gap = made.cut(face.path.along, face.path.across);
        const auto barred = [&] {
            const Repeating_guide around = straight_guide(held.site, turn, float2(bar_spacing, 0.0F), held.period);
            const Dual<2> place = around.path.along - metal::rint(around.path.along.value / around.step.x) * around.step.x;
            return gap.share * shape_coverage(abs(place) - 0.5F * bar_length, tread.draft) * metal::min(bar_height, tread.depth);
        };
        const Dual<2> filled = bar_height * bar_length > 0.0F ? barred() : Dual<2>();
        const Dual<2> cut = max(gap.share * tread.depth - filled - held.recess, 0.0F);
        const float width = metal::max(tread.spacing > 0.0F ? metal::max(tread.width[0], tread.width[1]) : 0.0F, tread.pitch * (1.0F - tread.land));
        const float steepness = safe_div(tread.depth, width);
        const float shade = gap.share.value * (1.0F + steepness - metal::sqrt(1.0F + steepness * steepness)) * (1.0F - frequency_clamp(safe_div(held.site.footprint(), width)));
        return held.raised(-cut).with<&Surface_state::edge, &Surface_state::recess, &Surface_state::recess_extent, &Surface_state::local_visibility>(max(held.edge, -gap.beside),
            held.recess + cut,
            tread.depth > held.recess_extent.x ? float2(tread.depth, width) : held.recess_extent,
            held.local_visibility * (1.0F - metal::min(shade, 1.0F)));
    };
    return tread.depth > 0.0F ? molded() : held;
}

// --- [INDENTER]

inline auto material_indenter::measured() const -> Outline_measure {
    const float2 sides = page();
    const Outline_measure whole{sides.x * sides.y, 2.0F * (sides.x + sides.y), 0.5F * metal::length(sides), metal::min(sides.x, sides.y)};
    return rolling() ? Outline_measure{width, 2.0F, 0.5F * width, width} : outline.stated() ? outline.measured(length) : whole;
}

[[gnu::always_inline]] static inline auto indented(const material_indenter& tool,
    const Impression& before,
    const Bearing_ground& ground,
    const material_bearing::Section& section,
    const Dual_vector<2, 2>& place,
    const Outline_sample& found,
    const Dual<2>& edge,
    const Dual<2>& rest,
    const uint name) -> Impression {
    return by_reference<true>([&]() __attribute__((always_inline)) -> Impression {
        constexpr float told_apart = 0.15F;
        const auto engraved = [&] {
            const float height = tool.page().y;
            const float turned = tool.rolling() ? height * metal::rint(safe_div(place[1].value, height)) : 0.0F;
            return max(tool.face(material_silhouette::page({{{place[0], place[1] - turned}}}, safe_div(tool.face.extent.y, height, 1.0F))), 0.0F);
        };
        const auto lugged = [&]() __attribute__((always_inline)) {
            const auto run = tool.outline.around(place, found.edge, float2(ground.print.area / tool.length, tool.length), tool.rim.pitch);
            return with<&material_tread::pitch>(tool.rim, run.pitch).cut(run.along, tool.rim_width + found.edge).share * tool.rim.depth;
        };
        const Dual<2> domed = tool.outline.crown * squared(saturate(1.0F + found.edge / max(found.radius, finest_relief)));
        const bool drawn = !tool.rolling() && tool.outline.stated();
        const bool bordered = drawn && tool.rim_width * tool.rim.pitch > 0.0F && found.edge.value > -tool.rim_width;
        const Dual<2> relief = (bordered                     ? lugged()
                                   : tool.tread.depth > 0.0F ? tool.tread.cut(place[1], place[0]).share * tool.tread.depth
                                                             : Dual<2>())
                               + (tool.face.field != 0U ? engraved() : Dual<2>());
        const Dual<2> kept = min(section.depth * (1.0F - found.load * (1.0F - domed)) + relief, section.depth);
        const bool walled = tool.rolling() || drawn;
        const Impression made = section.over(before, edge, kept, rest).bounded(walled ? edge : Dual<2>(INFINITY), section.depth.value, walled && edge.value < 0.0F ? name | 1U : 0U);
        const auto narrowed = [&]() __attribute__((always_inline)) {
            constexpr uint side = 3U;
            const float area = fold(Steps<side * side>(), 0.0F, [&](const uint tap, const float sum) {
                const float2 aside = (float2(tap % side, tap / side) - 1.0F) / float(side);
                const auto part = Dual_vector<2, 2>::made([&](const int axis) { return Dual<2>(place[axis].value + metal::dot(place[axis].slope, aside), place[axis].slope / float(side)); });
                return sum + shape_coverage(tool.outline(part, tool.length).edge).value / float(side * side);
            });
            const float share = metal::min(safe_div(area, shape_coverage(found.edge).value, 1.0F), 1.0F);
            const Dual<2> held(share, float2(0.0F), metal::float2x2(0.0F), share * (1.0F - share));
            return with<&Impression::rise, &Impression::pressed>(made, mix(before.rise, made.rise, held), mix(before.pressed, made.pressed, held));
        };
        const bool blurred = drawn && tool.outline.parts.count > 0U && ground.at.footprint() > told_apart * tool.length;
        return blurred ? narrowed() : made;
    });
}

template <typename Level>
[[gnu::always_inline]] inline auto material_indenter::pressed(
    const Impression& before, const Bearing_ground& ground, const Dual_vector<2, 2>& place, const float2 ahead, const float load, const uint name, const Level level) const -> Impression {
    const auto& print = ground.print;
    const float crumb = ground.strength.crumb;
    const auto section = ground.strength.under(pressure * load, print.breadth, ground.damp, before.pressed);
    const float beyond = print.reach + section.reach() + material_bearing::strewn * crumb + ground.at.footprint();
    const auto landed = [&]() __attribute__((always_inline)) {
        const bool drawn = !rolling() && outline.stated();
        const auto boxed = [&]() __attribute__((always_inline)) {
            const float2 bounds = rolling() ? float2(width, INFINITY) : page();
            return Outline_sample{max(abs(place[0]) - 0.5F * bounds.x, abs(place[1]) - 0.5F * bounds.y), 1.0F, 0.5F * metal::min(bounds.x, bounds.y)};
        };
        const Outline_sample found = drawn ? outline(place, length) : boxed();
        const Dual<2> edge = crumb > 0.0F ? found.edge + rough(ground.at, print.breadth, brownian, name) * (0.5F * crumb) : found.edge;
        const auto resting = [&] {
            const float2 span = rolling() ? float2(width, 0.0F) : float2(print.area / length, length);
            const float2 share = ahead * ahead;
            const float sharpest = 1.0F / print.reach;
            const float2 bend = metal::clamp(float2(metal::dot(share.yx, ground.convexity), rolling() ? 0.0F : metal::dot(share, ground.convexity)), -sharpest, sharpest);
            return 0.5F * (bend.x * (squared(place[0]) - span.x * span.x / 12.0F) + bend.y * (squared(place[1]) - span.y * span.y / 12.0F)) + level();
        };
        return edge.value < section.reach() + metal::length(edge.slope) ? indented(*this, before, ground, section, place, found, edge, resting(), name) : before;
    };
    return section.depth.value > 0.0F && (rolling() ? metal::abs(place[0].value) : metal::length(place.value())) < beyond ? landed() : before;
}

// --- [BEARING]

[[gnu::always_inline]] inline auto material_bearing::lying(const Surface_state& held, const Dual<2>& damp) const -> material_bearing {
    return by_reference([&]() __attribute__((always_inline)) -> material_bearing {
        constexpr float softest = 1.0e4F;
        constexpr float firm_earth = 0.15F;
        constexpr float collapsing = 8.3F;
        constexpr float bonded = 0.1F;
        const float loose = held.surroundings.loose.value;
        const float airy = loose > 0.0F ? metal::max(held.pores.value - loosest_packing, 0.0F) : 0.0F;
        const auto met = [&]() __attribute__((always_inline)) -> material_bearing {
            const float hardness = held.hardness.value;
            const float cohesion = hardness / firm_earth;
            const float bound = metal::saturate(cohesion + damp.value);
            const float softened = 3.0F * metal::saturate(cohesion) * (1.0F - metal::smoothstep(0.2F, 0.3F, hardness));
            const float stands = metal::max(bound, metal::saturate(airy / bonded));
            return {
                .pressure = softest * metal::exp(hardness_growth * hardness + softened * held.moisture.value - collapsing * airy),
                .stiffening = metal::mix(1.1F, 0.5F, metal::saturate(cohesion)),
                .softening = softened,
                .packing = 2.5F * metal::saturate(airy / bonded),
                .repose = 0.6F,
                .standing = 0.5F * stands,
                .binding = stands,
                .heave = 0.35F * damp.value,
                .crumb = 0.004F * stands * (1.0F - damp.value)
            };
        };
        const material_bearing stated = pressure > 0.0F ? *this : met();
        const float gives = metal::max(loose * metal::mix(airy / (1.0F - loosest_packing), 1.0F, metal::saturate(damp.value)), finest_relief);
        return stated.firm <= 0.0F && loose > 0.0F && metal::isfinite(held.bed.value) ? with<&material_bearing::firm>(stated, gives) : stated;
    });
}

[[gnu::always_inline]] inline auto material_bearing::Section::over(const Impression& before, const Dual<2>& edge, const Dual<2>& kept, const Dual<2>& rest) const -> Impression {
    return by_reference<true>([&]() __attribute__((always_inline)) -> Impression {
        const Dual<2> inside = shape_coverage(edge);
        const Dual<2> level = rest - depth;
        const Dual<2> reached = positive_share(before.rise - level);
        const Dual<2> brink = before.rise + rim * reached;
        const auto sunk = [&] {
            const Dual<2> floor = level + kept;
            const Dual<2> bank = (brink + edge * wall).without_unresolved_variance();
            const Dual<2> above = brink - mix(floor, bank, shape_coverage(floor - bank));
            const Dual<2> left = brink - positive_part(above);
            const float spared = 1.0F - positive_share(above).value;
            return with<&Dual<2>::variance, &Dual<2>::slope_covariance>(left, brink.variance * spared, brink.slope_covariance * spared);
        };
        const auto pushed = [&]() __attribute__((always_inline)) { return before.rise + exp(max(edge, 0.0F) * (-spill) / rim) * rim * reached; };
        const auto unseen = [&] {
            constexpr float crossing = 70.0F / 9.0F;
            const float span = metal::length(edge.slope);
            const float drop = metal::max(rim.value + depth.value - kept.value, 0.0F) * reached.value;
            const float taken = metal::min(safe_div(drop, wall.value * span), 1.0F);
            const float power = safe_div(drop * metal::min(wall.value, safe_div(1.0F, wall.value)), span) * (1.0F - taken);
            return unresolved_slopes(edge, crossing * inside.value * (1.0F - inside.value) * power);
        };
        const Dual<2> beside = inside.value < 1.0F && rim.value * spill > 0.0F ? pushed() : before.rise;
        const Dual<2> met = kept.value < depth.value ? inside * reached * shape_coverage(kept - depth) : Dual<2>();
        return with<&Impression::rise, &Impression::pressed>(before, inside.value > 0.0F ? mix(beside, sunk(), inside) + unseen() : beside, before.pressed + met * (1.0F - before.pressed));
    });
}

inline auto material_bearing::Section::mean(const Outline_measure outline) const -> float2 {
    const float taken = metal::max(depth.value * outline.area - safe_div(0.5F * outline.girth * depth.value * depth.value, wall.value), 0.0F);
    const float thrown = safe_div(outline.girth * rim.value * rim.value, spill);
    const float walls = (depth.value + rim.value) * metal::min(wall.value, safe_div(1.0F, wall.value));
    return safe_div(float2(thrown - taken, outline.girth * (walls + 0.5F * spill * rim.value)), float2(outline.area));
}

[[gnu::always_inline]] inline auto material_bearing::under(const float load, const float breadth, const Dual<2>& damp, const Dual<2>& packed) const -> Section {
    return by_reference<true>([&]() __attribute__((always_inline)) -> Section {
        constexpr float reference = 0.01F;
        constexpr float extreme = 16.0F;
        constexpr float steepest = 20.0F;
        const float friction = metal::tan(repose);
        const auto sunk = [&] {
            const Dual<2> excess = (damp * softening - packed * packing + metal::log(load / pressure)) / stiffening;
            const Dual<2> free = reference * exp(max(min(excess, extreme), -extreme));
            return (firm > 0.0F ? free / (1.0F + free / firm) : free) * (1.0F - recovery);
        };
        const Dual<2> depth = load * pressure * stiffening > 0.0F ? sunk() : Dual<2>();
        const auto formed = [&]() __attribute__((always_inline)) {
            const Dual<2> held = standing * saturate(1.0F - damp) * mix(4.0F * damp, 1.0F, binding);
            const float share = 0.5F * heave * breadth * friction;
            return Section{depth, min(friction + held / depth, steepest), share > 0.0F ? depth * sqrt(share / (share + depth)) : Dual<2>(), friction};
        };
        return depth.value > 0.0F ? formed() : Section{0.0F, 1.0F};
    });
}

// --- [PRESSING]

template <typename Press>
[[gnu::always_inline]] static inline auto impressed(const Surface_state& held, const material_bearing strength, const material_shrinkage& breaking, const float wetness, const Press press)
    -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        constexpr float stiffer = 10.0F;
        const auto& around = held.surroundings;
        const Dual<2> damp = max(held.moisture.field(), wetness);
        const material_bearing ground = strength.lying(held, damp);
        const Dual<2> level = around.spanned > 0.0F ? around.level.field() : held.coat.without_unresolved_variance();
        const Dual<2> relief = held.coat - level;
        const float stone = metal::isfinite(held.constituent_breadth) ? 0.5F * held.constituent_breadth : 0.0F;
        const Dual<2> grain = stone > 0.0F ? max(min(relief, stone), -stone) : Dual<2>();
        const Dual<2> yielding = stone > 0.0F ? (relief - grain).without_unresolved_variance() : relief;
        const Impression left = press(ground, damp, Impression{.rise = yielding});
        const Dual<2> moved = (left.rise - yielding).without_unresolved_variance();
        const auto pressed = [&]() __attribute__((always_inline)) {
            const Surface_state broken = breaking.broken(held, left.pressed);
            const Dual<2> loose = around.loose;
            const Dual<2> lying = loose.value > 0.0F ? max(loose + moved, 0.0F) : loose;
            const bool collapsed = loose.value > 0.0F && broken.pores.value > material_bearing::loosest_packing;
            const Dual<2> packed = collapsed ? min(max(1.0F - (1.0F - broken.pores) * loose / max(lying, finest_relief), material_bearing::loosest_packing), broken.pores)
                                             : broken.pores * (1.0F + left.pressed * expm1(-ground.packing / stiffer));
            const Dual<2> firmer = collapsed ? (broken.pores - packed) / (broken.pores - material_bearing::loosest_packing) : left.pressed;
            const Dual<2> face = level + left.rise + grain + added(broken.coat, -held.coat, -1.0F);
            return left.marked(broken)
                .with<&Surface_state::height, &Surface_state::coat, &Surface_state::hardness, &Surface_state::pores, &Surface_state::wear, &Surface_state::recess, &Surface_state::surroundings>(
                    face - (broken.coat - broken.height).without_unresolved_variance(),
                    face,
                    saturate(broken.hardness + firmer * (ground.packing / material_bearing::hardness_growth)),
                    packed,
                    metal::max(broken.wear, left.pressed.value),
                    broken.recess - min(moved, 0.0F),
                    with<&Surface_surroundings::loose>(broken.surroundings, lying));
        };
        return held.ice.value >= 0.0F && (moved.value != 0.0F || left.pressed.value > 0.0F || metal::isfinite(left.wall.value)) ? pressed() : held;
    });
}

// --- [TRACKS]

template <>
inline constexpr constant bool separate_formation<material_tracks> = false;

[[gnu::always_inline]] inline auto material_tracks::operator()(const Surface_state held) const -> Surface_state {
    constexpr float heaviest = 2.5F;
    constexpr float repeated = 1.0F / 3.0F;
    constexpr float loose = 0.2F;
    const Surface_location at = held.site;
    const Dual<2> pixel = at.pixel();
    const bool stepping = !indenter.rolling();
    const Outline_measure print = indenter.measured();
    const float step = stepping ? 0.5F * stride : lanes.spacing;
    const float2 convexity = held.shape(print.reach).convexity;

    const auto crossed = [&](const material_bearing& ground, const Dual<2>& damp, const Impression& untrodden) __attribute__((always_inline)) -> Impression {
        const float load = metal::powr(metal::max(passes, 1.0F), repeated * ground.stiffening);
        const auto section = [&](const float carried) __attribute__((always_inline)) { return ground.under(indenter.pressure * load * carried, print.breadth, damp, Dual<2>()); };
        const float margin = print.reach + section(metal::exp(heaviest * unevenness)).reach() + material_bearing::strewn * ground.crumb;
        const auto landed = [&](const Impression& before, const Dual_vector<2, 2>& place, const float2 ahead, const float draw, const uint name) __attribute__((always_inline)) {
            const float own = unevenness > 0.0F ? load * lognormal(unevenness, normal_quantile(draw)) : load;
            return indenter.pressed(before, {ground, damp, at, convexity, print}, place, ahead, own, name, [] { return 0.0F; });
        };
        const auto crossing = [&](const uint index, const Impression& before) __attribute__((always_inline)) {
            const uint own = index > 0U ? branch(lanes.seed, uint(material_track_crossings) + index) : lanes.seed;
            const material_lanes ways = with<&material_lanes::direction, &material_lanes::seed>(lanes, lanes.direction + disorder * (2.0F * unit_draws(uint2(branch(own, 3U))).x - 1.0F), own);
            const float2 ahead = bearing(ways.direction);
            const Lane_place place = ways.placed(at, step, held.period);
            const auto rolled = [&](const Track_lane& way, const Impression& so) __attribute__((always_inline)) {
                const Dual<2> beside = ways.gauge > 0.0F ? abs(way.across) - 0.5F * ways.gauge : way.across;
                return landed(so, {{{beside, way.along}}}, ahead, way.draw.y, way.name ^ (uint(way.across.value < 0.0F) << 1U));
            };
            const auto trodden = [&](const Track_lane& way, const int count, const Impression& so) __attribute__((always_inline)) {
                const uint4 words = hashed(int4(place.lattice.wrapped(int2(count, way.index)), 0, 1), ways.seed);
                const float4 draw = unit_draws(words);
                const float hand = (count & 1) == 0 ? -1.0F : 1.0F;
                const Dual<2> along = way.along - (float(count) + way.draw.w + loose * (draw.x - 0.5F)) * step;
                const auto foot = rotation(hand * splay) * Dual_vector<2, 2>{{{way.across - 0.5F * hand * ways.gauge, along}}};
                return landed(so, {{{foot[0] * hand, foot[1]}}}, ahead, draw.y, words.w);
            };
            const auto walked = [&](const Track_lane& way, const Impression& so) __attribute__((always_inline)) {
                const float middle = way.along.value / step - way.draw.w;
                const float reached = (margin + pixel.value) / step + 0.5F * loose;
                const float first = metal::ceil(middle - reached);
                return fold(Steps<material_track_steps>(metal::floor(middle + reached) - first + 1.0F), so, [&](const uint order, const Impression& earlier) __attribute__((always_inline)) {
                    return trodden(way, int(first) + int(order), earlier);
                });
            };
            return ways.followed(place, margin, before, [&](const Impression& so, const Track_lane& way) __attribute__((always_inline)) { return stepping ? walked(way, so) : rolled(way, so); });
        };
        const Dual<2> crowd = (1.0F + (2.0F * margin + lanes.spacing + lanes.gauge + pixel) / lanes.spacing) / float(material_track_lanes);
        const Dual<2> seen = frequency_clamp(max(pixel / (stepping ? indenter.length : lanes.spacing), crowd));
        const Impression near = seen.value > 0.0F ? fold(Steps<material_track_crossings>(crossings), untrodden, crossing) : untrodden;
        const auto blurred = [&]() __attribute__((always_inline)) {
            const auto usual = section(1.0F);
            const float2 mean = usual.mean(print);
            const float area = lanes.share * print.area * (stepping || lanes.gauge == 0.0F ? 1.0F : 2.0F) / (lanes.spacing * (stepping ? step : 1.0F));
            const float cover = -expm1(-float(crossings) * area);
            const Dual<2> covered(cover, float2(0.0F), metal::float2x2(0.0F), cover * (1.0F - cover));
            const Dual<2> floor = untrodden.rise * metal::sqrt(1.0F - positive_share(untrodden.rise + usual.depth).value) + mean.x;
            return with<&Impression::rise, &Impression::pressed>(
                near, mix(mix(untrodden.rise, floor, covered), near.rise, seen) + at.unresolved_slopes(mean.y * cover, seen.value), mix(Dual<2>(cover), near.pressed, seen));
        };
        return seen.value < 1.0F ? blurred() : near;
    };
    const bool taken = indenter.active() && float(crossings) * lanes.spacing * lanes.share * (stepping ? stride : 1.0F) > 0.0F;
    return taken ? impressed(held, strength, breaking, wetness, crossed) : held;
}

// --- [IMPRINTS]

template <>
inline constexpr constant bool separate_formation<material_imprints> = false;

[[gnu::always_inline]] inline auto material_imprints::operator()(const Surface_state held) const -> Surface_state {
    const float2 period = held.period.length;
    return impressed(held, strength, breaking, wetness, [&](const material_bearing& ground, const Dual<2>& damp, const Impression& untouched) __attribute__((always_inline)) {
        const auto pressed = [&](const uint index, const Impression& before, const Surface_location& at, const auto resting) __attribute__((always_inline)) {
            const material_imprint mark = marks.first[index];
            const float2 ahead = bearing(mark.direction);
            const float2 aside = at.point.xy - float2(mark.place);
            const Surface_location own = with<&Surface_location::point>(at, float3(aside - period * metal::rint(safe_div(aside, period)), 0.0F));
            const Dual_vector<2, 2> place{{{plane_axis(own, float2(-ahead.y, ahead.x)) * (mark.mirrored != 0U ? -1.0F : 1.0F), plane_axis(own, ahead)}}};
            const Outline_measure print = mark.indenter.measured();
            const auto level = [&] { return mark.indenter.rolling() ? 0.0F : resting(index, float3(float2(mark.place), at.point.z)); };
            return mark.indenter.pressed(before, {ground, damp, at, held.shape(print.reach).convexity, print}, place, ahead, mark.load, branch(seed, index), level);
        };
        const auto resting = [&](const uint index, const float3 middle) {
            const Surface_location under{middle, float3(0.0F), float3(0.0F)};
            const auto even = [](const uint, const float3) { return 0.0F; };
            return fold(Steps<field_rows_limit>(index), Impression{}, [&](const uint earlier, const Impression& before) __attribute__((always_inline)) {
                return pressed(earlier, before, under, even);
            }).rise.value;
        };
        return fold(
            Steps<field_rows_limit>(marks.count), untouched, [&](const uint index, const Impression& before) __attribute__((always_inline)) { return pressed(index, before, held.site, resting); });
    });
}

#endif
