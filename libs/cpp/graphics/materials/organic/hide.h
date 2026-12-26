#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../stage.h"
#include "../structure/fractures.h"
#include "../structure/nap.h"
#include "../structure/strands.h"

#ifdef __METAL_VERSION__
#include "../aggregates/matrix.h"
#include "../structure/relief.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_follicle_kinds = 2, material_follicle_members = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_pelt {
    float heading PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of the spine");
    float spine PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Distance of the spine from the origin");
    float breadth PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance either side of the spine over which cells keep their width") USUAL(0.02F, 0.5F);
    float transition PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance beyond it over which they reach the width they have on the flank") USUAL(0.03F, 0.5F);
    float flank PARAMETER(parameter_unit_one, -0.95F, 8.0F, "Width a cell gains from spine to flank, over its width at the spine") USUAL(-0.7F, 2.0F);
    float bow PARAMETER(parameter_unit_per_meter, 0.0F, 100.0F, "Curvature of a row where it crosses the spine, straightening toward the flanks") USUAL(0.0F, 6.0F);
    float stretch PARAMETER(parameter_unit_one, -0.5F, 1.0F, "Elongation along the spine");
    float softness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Lie of the skin that strays by small places too at 0, by whole regions alone at 1") USUAL(0.5F, 0.9F);
    float drift PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance the lie of the skin strays from the spine over one region");
    float region PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of a region of the animal") USUAL(0.05F, 0.6F);
#ifdef __METAL_VERSION__
    auto widened(const float counted) const -> float;

    auto mapped(const Surface_location at, const uint seed) const -> struct Pelt_coordinates;
#endif
} material_pelt;

typedef struct material_rows {
    packed_float2 pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between rows along the spine and between neighbors of a row, at the spine") USUAL(0.0002F, 0.03F);
    float nesting PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Share of its length a scale reaches between those of the next row, none for upright rows and 0.5 for diamonds");
    float stagger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift of each row over the one before, in neighbors, 0.5 for diagonal rows");
    float shuffle PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift each row draws for itself, in neighbors, so joints across rows never line up");
    float irregularity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Departure of a member from its place, in its own size");
    float division PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Length over width a member keeps as its row splits into 2, then 3, 0 for rows that never split") USUAL(0.8F, 2.5F);
    float squareness PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Outline from round at 0 toward square at 1, lost with the area of members that shrink on the flank");
#ifdef __METAL_VERSION__
    auto laid() const -> bool { return metal::min(pitch.x, pitch.y) > 0.0F; }

    auto nearest(const struct Pelt_coordinates skin, const float corner, const uint seed) const -> struct Row_element;
#endif
} material_rows;

typedef struct material_creases {
    material_fractures lines MEANING("Order the creases formed in, each ending on an older one, their opening being the width of a crease");
    float steepness PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Depth of a crease over half its width, none at 0 and a ridge below it") USUAL(0.1F, 1.5F);
    float fullness PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Section of a cell, a cushion with sharp creases below 1 and a plate with steep sides above it") USUAL(0.7F, 3.0F);
    float ending PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Slope at which a crease runs out toward an older one that stayed shut") USUAL(0.02F, 0.5F);
    float shortest PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Length at which a crease opens, over the width of the finest cell") USUAL(0.4F, 1.0F);
    float strain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far bending opened the skin along these creases");
    float coarsening PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Doublings of cell size between the finest zones and the coarsest, where the youngest creases stayed shut") USUAL(0.0F, 2.0F);
    float gathered PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the skin under bands of creases, 0 for creases all over") USUAL(0.0F, 0.5F);
    packed_float2 band PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length and width of such a band, along the set and across it") USUAL(0.015F, 0.15F);
    float fraying PARAMETER(parameter_unit_one, 0.01F, 2.0F, "Border over which such a band thins out, over the deviation between places") USUAL(0.2F, 0.8F);
#ifdef __METAL_VERSION__
    auto formed() const -> bool { return steepness != 0.0F && fullness > 0.0F; }
#endif
} material_creases;

typedef struct material_scales {
    material_rows rows;
    float valley PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the fold between scales at half its depth, 0 for none") USUAL(0.0003F, 0.003F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Depth of that fold") USUAL(0.0001F, 0.002F);
    float fullness PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Section of a scale, a cushion below 1 and a flat plate with steep sides above it") USUAL(0.8F, 3.0F);
    float corner PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far a round scale draws back from its corners, leaving pockets of skin");
    float lap PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Halvings of the fold from the side of a scale to its free rear end, and doublings to its hinge in front");
    float skin PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Half the width of the bare skin at the bottom of the fold");
    float tilt PARAMETER(parameter_unit_radian, 0.0F, 0.5F, "Standard deviation of the slope of a scale's face") USUAL(0.0F, 0.04F);
#ifdef __METAL_VERSION__
    auto grown(const struct Pelt_coordinates coordinates, const uint seed) const -> struct Scale_relief;
#endif
} material_scales;

typedef struct ROLE(finish, 0.05F) material_emboss {
    material_pelt anatomy MEANING("Lie of the scales on the plate");
    material_scales scales MEANING("Scales or squares engraved in the plate, none at a valley of 0");
    material_creases creases MEANING("Creases engraved in it, none at a steepness of 0");
    float flattening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the relief below that the press irons out");
    uint32_t seed MEANING("Draw of the plate");
    STAGE
} material_emboss;

typedef struct material_follicles {
    material_rows groups MEANING("Rows the groups of hairs stand in");
    uint32_t members PARAMETER(parameter_unit_one, 0, material_follicle_members, "Hairs in a group, 0 for bare skin");
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Distance between hairs of a group");
    float gathering PARAMETER(parameter_unit_one, 0.0F, 1.0F, "A group stands in a row across the spine at 0 and in a ring at 1");
    float arch PARAMETER(parameter_unit_one, -2.0F, 2.0F, "Lag of the outer hairs of such a row behind the middle one, over the distance to the next");
    float scatter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Departure of a hair from its place in the group, over the distance to the next");
    float bald PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the regions of the body that grow none");
    float thinning PARAMETER(parameter_unit_one, 0.01F, 4.0F, "Border over which hairs thin out toward such a region, over the deviation between regions") USUAL(0.2F, 1.0F);
    float closed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the hairs that left no open mouth");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Median radius of a mouth") USUAL(0.00002F, 0.001F);
    float radius_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of that radius");
    float slant PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Length a mouth gains along the spine over its width, as hairs leave the skin at an angle");
    float depth PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Depth of a mouth over its radius");
    float lid PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a mouth the skin behind it covers, leaving a crescent");
    float nodule PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Radius of the raised skin around a mouth, which turns creases aside, 0 for none");
    float rise PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Height of that skin over its radius");
    float oval PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Length that skin gains along the spine over its width");
    float lean PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Distance of the mouth from the middle of it, over its radius, along the spine");
    float stain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light the raised skin loses against the field");
} material_follicles;

typedef struct ROLE(finish, 0.05F) material_sueding {
    material_nap nap MEANING("How the raised fibers lie");
    material_strands fibers MEANING("Bundles of fiber thick enough to see one by one");
    float matting PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Distance bundles stray from the lie of the nap over one clump") USUAL(0.0F, 0.0003F);
    float gap PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light lost between bundles and on the ones that lie lowest");
    float sanding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the grain ground away before the fibers rise, all of it on a split");
    STAGE
} material_sueding;

typedef struct ROLE(substance, 0.1F) material_hide {
    material_constituent body MEANING("Tanned fiber before any dye");
    material_pelt anatomy;
    material_creases folds MEANING("Creases bending left");
    material_creases grain MEANING("Creases the skin grew with");
    material_follicles follicles MEANING("Coarse hairs, then fine ones")[material_follicle_kinds];
    material_strands scars MEANING("Healed cuts, where no grain grew back");
    material_sueding sueding;
    float uptake PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Porosity of open creases and follicles above that of the domes");
    float matting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Gloss creases and follicles lose against the domes");
    float diffuse_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Flattening of the body's falloff, as open fiber turns light back") USUAL(0.2F, 1.0F);
    uint32_t seed MEANING("Draw of the hide");
    STAGE
} material_hide;

typedef struct material_marking {
    packed_float3 color COLOR("Color of the marked scales, linear Rec.709");
    float strength PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Strength of the marking");
    packed_float3 rim COLOR("Color of the scales beside them, linear Rec.709");
    float rim_strength PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Strength of that rim");
    material_creases figure MEANING("Network the marking follows");
    float band PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of the marking, 0 for none");
    float rim_width PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of the rim");
    float scatter PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Standard deviation of the border from scale to scale");
} material_marking;

typedef struct ROLE(substance, 0.3F) material_reptile {
    material_constituent plate MEANING("Horn of a scale");
    material_constituent hinge MEANING("Bare skin between scales");
    material_pelt anatomy;
    material_scales scales;
    material_creases wrinkles MEANING("Creases on the face of a scale");
    material_marking marking;
    float keel PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height of a ridge along the middle of a scale, lost with the area of scales that shrink on the flank");
    float keel_width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of that ridge");
    float slit PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width and depth of the slit along its crest, 0 for none");
    float stain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light the slit loses");
    float organ PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Radius of the sense organ near the rear of a scale, 0 for none");
    packed_float2 organ_place PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Place of that organ behind the middle of a scale and the farthest beside it, over half its size") USUAL(0.0F, 0.9F);
    float organ_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the scales that carry one");
    float shading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light a scale loses toward its rim");
    float rim PARAMETER(parameter_unit_one, 0.01F, 2.0F, "Width of that shade, over half the narrow side of a scale") USUAL(0.1F, 0.5F);
    float variety PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of tone between scales");
    float haze PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the reflection a wider lobe takes, as layers of horn scatter it") USUAL(0.0F, 0.6F);
    float haze_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of that lobe between the roughness and 1");
    uint32_t seed MEANING("Draw of the animal");
    STAGE
} material_reptile;

#ifdef __METAL_VERSION__

struct Pelt_coordinates {
    material_pelt body;
    Surface_location at;
    float tilt;
    float counted;
    float width;
    float region;

    auto kept() const -> float { return metal::min(width * width, 1.0F); }
};

struct Row_element {
    Dual<2> along;
    Dual<2> across;
    Dual<2> edge;
    float2 half_extent;
    float rear;
    float4 draw;
    uint element;
};

struct Scale_relief {
    Row_element member;
    Dual<2> height;
    Dual<2> face;
    float seen;
    float bare;
};

struct Crease_relief {
    Dual<2> depth = 0.0F;
    Dual<2> edge = -FLT_MAX;
    Dual<2> most = INFINITY;
    float openness = 0.0F;
    float seen = 1.0F;
    uint element = 0U;
};

struct Follicle_relief {
    Surface_location at;
    Dual<2> height = 0.0F;
    float openness = 0.0F;
    float raised = 0.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PROFILES]

static inline auto crease_profile(const Dual<2> distance, const float reach, const float fullness, const float pixel) -> Dual<2> {
    constexpr float faded = 32.0F;
    const auto fallen = [&] { return exp(-powr(min(sqrt(squared(distance) + 0.25F * pixel * pixel) * (1.0F / reach), metal::powr(faded, 1.0F / fullness)), fullness)); };
    return metal::min(reach, fullness) > 0.0F ? fallen() : Dual<2>(0.0F);
}

static inline auto unresolved(const float lost) -> Dual<2> { return {0.0F, 0.0F, metal::float2x2(0.0F), 0.0F, lost}; }

// --- [COORDINATES]

inline auto material_pelt::widened(const float counted) const -> float {
    const float rate = 0.5F * flank * (2.0F + flank) / metal::max(transition, FLT_EPSILON);
    return metal::clamp(1.0F + rate * (metal::abs(counted) - breadth), 1.0F + metal::min(flank, 0.0F), 1.0F + metal::max(flank, 0.0F));
}

inline auto material_pelt::mapped(const Surface_location at, const uint seed) const -> Pelt_coordinates {
    constexpr uint octaves = 3U;
    const Wander lie = drift > 0.0F ? wander<octaves>(at.point, region, softness, 1.0F, at.footprint(), seed) : Wander{float4(0.0F), metal::matrix<float, 3, 4>(0.0F)};
    const float2 forward = bearing(heading);
    const auto lane = [&](const float2 axis) {
        const float4 across(drift * axis, 0.0F, 0.0F);
        const float3 bent(metal::dot(lie.rate[0], across), metal::dot(lie.rate[1], across), metal::dot(lie.rate[2], across));
        return Dual<2>(metal::dot(at.point.xy, axis) + metal::dot(lie.shift, across), at.differential(float3(axis, 0.0F) + bent));
    };
    const Dual<2> aside = (lane(float2(-forward.y, forward.x)) - spine) * metal::sqrt(1.0F + stretch);
    const Dual<2> turned = aside * bow;
    const Dual<2> secant = sqrt(1.0F + squared(turned));
    const Dual<2> along = lane(forward) * (1.0F / (1.0F + stretch)) + aside * (turned / (1.0F + secant));
    const float away = metal::abs(aside.value);
    const float changed = metal::saturate((away - breadth) / metal::max(transition, FLT_EPSILON));
    const float width = metal::sqrt(1.0F + flank * (2.0F + flank) * changed);
    const float counted = metal::min(away, breadth) + 2.0F * transition * changed / (1.0F + width) + metal::max(away - breadth - transition, 0.0F) / (1.0F + flank);
    return {
        *this,
        {float3(along.value, aside.value, at.point.z), float3(along.slope.x, aside.slope.x, at.dx.z), float3(along.slope.y, aside.slope.y, at.dy.z)},
        turned.value / secant.value,
        metal::copysign(counted, aside.value),
        width,
        lie.standard().w
    };
}

// --- [CELL_PLACEMENT]

inline auto material_rows::nearest(const Pelt_coordinates skin, const float corner, const uint seed) const -> Row_element {
    struct Candidate {
        float2 offset;
        float2 half_extent;
        uint4 words;
        float level = INFINITY;
    };

    struct Rivals {
        Candidate first;
        Candidate second;
    };

    const float2 spaced(pitch);
    const float2 place(skin.at.point.x / spaced.x, skin.counted / spaced.y);
    const float whole = metal::floor(place.x);
    const float open = 1.0F - squareness * skin.kept();
    const float power = 2.0F / open;
    const auto shifted = [&](const float line) { return metal::fract(stagger * line + shuffle * unit_draws(int2(int(line), 0), seed).x); };
    const auto split = [&](const float column) { return division > 0.0F ? metal::max(metal::rint(spaced.x / (spaced.y * skin.body.widened(column * spaced.y) * division)), 1.0F) : 1.0F; };
    const float own = shifted(whole);
    const auto placed = [&](const uint index) {
        const float aside = float(index % 3U) - 1.0F;
        const float near = split(metal::floor(place.y - own) + aside + 0.5F + own);
        const float step = metal::floor(metal::fract(place.x) * near) + float(index / 3U) - 1.0F;
        const float turn = float(step >= near) - float(step < 0.0F);
        const float line = whole + turn;
        const float shift = shifted(line);
        const float column = metal::floor(place.y - shift) + aside;
        const float middle = column + 0.5F + shift;
        const float count = split(middle);
        const float part = turn < 0.0F ? count - 1.0F : turn > 0.0F ? 0.0F : step;
        const uint4 words = hashed(int4(int(line), int(column), int(part), 0), seed);
        const float2 stray = irregularity * (unit_draws(words).xy - 0.5F);
        const float alternate = (metal::fract(stagger * (line * (count - 1.0F) + part)) - 0.5F * stagger) * float(count > 1.0F);
        const float counted = (middle + alternate + stray.y) * spaced.y;
        const float width = skin.body.widened(counted);
        const float2 half_extent = 0.5F * float2(spaced.x / (count * (1.0F - nesting)), width * spaced.y);
        const float2 offset(skin.at.point.x - (line + (part + 0.5F + stray.x) / count) * spaced.x, 0.5F * (skin.width + width) * (skin.counted - counted));
        const float2 ratio = metal::powr(metal::abs(offset / half_extent), power);
        return Candidate{offset, half_extent, words, ratio.x + ratio.y};
    };
    const Rivals rivals = fold(Steps<9U>(), Rivals{}, [&](const uint index, const Rivals held) {
        const Candidate next = placed(index);
        return next.level < held.first.level ? Rivals{next, held.first} : next.level < held.second.level ? Rivals{held.first, next} : held;
    });
    const Candidate home = rivals.first;
    const auto radius = [&](const Candidate at) { return metal::powr(at.level, 1.0F / power); };
    const auto climb = [&](const Candidate at) { return safe_div(radius(at) * metal::powr(metal::abs(at.offset / at.half_extent), power), at.level * at.offset); };
    const auto measured = [&](const float level, const float2 rate) -> Dual<2> {
        return Dual<2>(level, skin.at.differential(float3(rate, 0.0F))) * safe_div(1.0F, metal::length(float2(rate.x, rate.y + rate.x * skin.tilt)));
    };
    const float2 outward = climb(home);
    const float2 parting = outward - climb(rivals.second);
    const Dual<2> border = measured(radius(rivals.second) - radius(home), -parting);
    const Dual<2> rim = measured(metal::exp2((1.0F - 2.0F * nesting - corner * open) / power) - radius(home), -outward);
    const bool drawn_back = corner > 0.0F && rim.value < border.value;
    return {
        {home.offset.x, skin.at.differential(float3(1.0F, 0.0F, 0.0F))},
        {home.offset.y, skin.at.differential(float3(0.0F, 1.0F, 0.0F))},
        drawn_back ? rim : border,
        home.half_extent,
        safe_normalize(drawn_back ? outward : parting).x,
        unit_draws(pcg(home.words)),
        home.words.x
    };
}

// --- [SCALES]

inline auto material_scales::grown(const Pelt_coordinates coordinates, const uint seed) const -> Scale_relief {
    const float pixel = coordinates.at.footprint();
    const Row_element member = rows.nearest(coordinates, corner, seed);
    const float narrow = metal::min(member.half_extent.x, member.half_extent.y);
    const float seen = noise_visibility(pixel / narrow);
    const float half_width = 0.5F * valley;
    const Dual<2> fold = crease_profile(max(member.edge, 0.0F), half_width * metal::exp2(-lap * member.rear) * metal::powr(M_LN2_F, -safe_div(1.0F, fullness)), fullness, pixel);
    const float2 leaned = tilt * normal_quantile(member.draw.xy);
    const float2 plate = metal::saturate(1.0F - skin / member.half_extent);
    const float lost = safe_div(depth * depth, half_width * narrow) * (1.0F - noise_visibility(pixel / valley)) * pixel * pixel;
    return {
        member,
        ((1.0F - fold) * (member.along * leaned.x + member.across * leaned.y) - fold * depth) * seen + unresolved(lost),
        1.0F - fold,
        seen,
        metal::mix(1.0F - plate.x * plate.y, coverage(member.edge - skin).value * float(skin > 0.0F), seen)
    };
}

// --- [CREASES]

static inline auto sample_creases(const material_creases set, const Surface_location at, const float coarseness = 1.0F) -> Crease_relief {
    constexpr float2 opening_up(0.8F, 1.2F);
    constexpr uint band_octaves = 2U;
    const material_fractures lines = set.lines;
    const float pixel = metal::max(at.footprint(), FLT_MIN);
    const float finest = metal::sqrt(lines.across * lines.along * metal::exp2(-float(lines.divisions)));
    const float broad = metal::max(0.5F * finest / pixel, 1.0F);
    const Fracture_frame frame = with<&Fracture_frame::stock, &Fracture_frame::blur>(framed(lines, {at.point, at.dx * broad, at.dy * broad}), at, pixel);
    const auto banded = [&] {
        const float2 band(set.band);
        const float standard = wander<band_octaves>(float3(frame.at.yx / band, 0.0F), 1.0F, brownian, 1.0F, pixel / metal::min(band.x, band.y), branch(lines.seed, 3U)).standard().x;
        return metal::saturate(0.5F + (standard - normal_quantile(1.0F - set.gathered)) / metal::max(set.fraying, FLT_EPSILON));
    };
    const float reached = set.gathered > 0.0F ? banded() : 1.0F;
    const float least = metal::max(set.shortest * finest * coarseness * metal::exp2(set.coarsening * metal::saturate(0.5F + 0.5F * frame.gathering.standard)), FLT_EPSILON);
    const auto met = [&](const Fracture found, const Crease_relief held) {
        const float formed = lines.share < 1.0F ? openness(frame, found.name) : 1.0F;
        const float open = reached * formed * metal::smoothstep(opening_up.x * least, opening_up.y * least, found.length);
        const float standard = M_SQRT1_2_F * (normal_quantile(unit_draws(uint2(found.name << 16U)).x) + frame.texture);
        const float across = safe_normalize(found.gradient).x;
        const float width = found.opening * lognormal(lines.aperture_spread, standard) * metal::mix(1.0F, across * across, lines.bias);
        const float reach = metal::max(metal::min(0.5F * width, found.limit), FLT_MIN);
        const Dual<2> distance = frame.measured(found.distance, found.gradient);
        const Dual<2> peak = min(open * metal::abs(set.steepness) * reach, held.most);
        const Dual<2> section = crease_profile(distance, reach, set.fullness, pixel);
        return Crease_relief{
            max(held.depth, peak * section), open > 0.5F ? max(held.edge, -distance) : held.edge, min(held.most, peak + distance * set.ending), metal::max(held.openness, open * section.value)
        };
    };
    const Divided<Crease_relief> grown = lines.divisions > 0U ? network(lines, frame, Crease_relief{}, met) : Divided<Crease_relief>{Piece{}, Crease_relief{}};
    const Crease_relief whole = fold(Steps<material_fracture_sheets>(lines.sheets), grown.state, [&](const uint generation, const Crease_relief held) {
        return sheets(lines, frame, generation, Crease_relief{held.depth, held.edge, INFINITY, held.openness}, met);
    });
    const float youngest = lines.aperture * metal::powr(metal::exp2(-0.5F * float(lines.divisions)), lines.scaling);
    const float lost = reached * lines.share * set.steepness * set.steepness * metal::min(youngest / finest, 1.0F) * (1.0F - noise_visibility(pixel / metal::max(youngest, FLT_MIN))) * pixel * pixel;
    return {whole.depth * metal::copysign(1.0F, set.steepness) + unresolved(lost), whole.edge, whole.most, whole.openness, noise_visibility(pixel / finest), grown.piece.identity};
}

// --- [EMBOSSING]

inline auto material_emboss::operator()(const Surface_state held) const -> Surface_state {
    const float kept = 1.0F - flattening;
    const Surface_state ironed = held.with<&Surface_state::height, &Surface_state::coat, &Surface_state::pores>(held.height * kept, held.coat * kept, held.pores * kept);
    const auto engraved = [&](const Surface_state plate, const Dual<2> rise, const Dual<2> edge, const float openness) {
        return plate.raised(rise).with<&Surface_state::pores, &Surface_state::edge>(metal::max(plate.pores, openness), max(plate.edge, edge));
    };
    const auto scaled = [&] {
        const Scale_relief found = scales.grown(anatomy.mapped(held.stock, branch(seed, 0U)), branch(seed, 1U));
        return engraved(ironed, found.height, -found.member.edge, 1.0F - found.face.value).with<&Surface_state::element>(found.member.element);
    };
    const Surface_state pressed = scales.valley * scales.fullness > 0.0F && scales.rows.laid() ? scaled() : ironed;
    const auto wrinkled = [&] {
        const Crease_relief found = sample_creases(creases, held.stock);
        return engraved(pressed, -found.depth, found.edge, found.openness);
    };
    return creases.formed() ? wrinkled() : pressed;
}

// --- [FOLLICLES]

static inline auto sample_follicles(const material_follicles set, const Pelt_coordinates skin, const Follicle_relief before, const uint seed) -> Follicle_relief {
    const float pixel = skin.at.footprint();
    const float living = set.bald > 0.0F ? metal::smoothstep(0.0F, metal::max(set.thinning, FLT_EPSILON), skin.region - normal_quantile(set.bald)) : 1.0F;
    const float2 radii = living * float2(set.radius, set.nodule);
    const float2 stretch = 1.0F + float2(set.slant, set.oval);
    const auto visibility = [&](const float extent) { return extent > 0.0F ? noise_visibility(0.5F * pixel / extent) : 0.0F; };
    const float2 seen(visibility(radii.x * stretch.x), visibility(radii.y * stretch.y));
    const float count = float(set.members);
    const auto stood = [&] {
        const Row_element group = set.groups.nearest(skin, 0.0F, seed);
        const uint4 words = pcg(uint4(group.element, seed, 0U, 0U));
        return fold(Steps<material_follicle_members>(set.members), before, [&](const uint member, const Follicle_relief held) {
            const float4 own = unit_draws(pcg(words + member));
            const float rank = float(member) - 0.5F * (count - 1.0F);
            const float2 lined(-set.arch * metal::abs(rank), rank);
            const float2 ringed = bearing(math_tau * (group.draw.z + float(member) / count)) * (0.5F / metal::sin(M_PI_F / metal::max(count, 2.0F)) * float(set.members > 1U));
            const float2 center = set.spacing * (metal::mix(lined, ringed, set.gathering) + set.scatter * (own.xy - 0.5F));
            const float2 size = radii * lognormal(set.radius_spread, normal_quantile(own.z));
            const Dual<2> x = group.along - center.x;
            const Dual<2> y = group.across - center.y;
            const auto grown = [&] {
                const float2 visible(visibility(size.x * stretch.x), visibility(size.y * stretch.y));
                const auto mound = [&](const Dual<2> along, const float2 axes) {
                    const Dual<2> reached = squared(along * (1.0F / axes.x)) + squared(y * (1.0F / axes.y));
                    return exp(-squared(reached));
                };
                const auto opened = [&]() -> Follicle_relief {
                    const float2 mouth(size.x * stretch.x, size.x);
                    const Dual<2> from = x + set.lean * size.y;
                    const Dual<2> hole = mound(from, mouth) * (set.lid > 0.0F ? 1.0F - mound(from - 2.0F * (1.0F - set.lid) * mouth.x, mouth) : Dual<2>(1.0F));
                    return {held.at, held.height - hole * (set.depth * size.x * visible.x), metal::max(held.openness, hole.value * visible.x), held.raised};
                };
                const Follicle_relief open = visible.x > 0.0F ? opened() : held;
                const auto swollen = [&] {
                    const float inverse = 1.0F / size.y;
                    const Dual<2> within = (1.0F - exp(-squared(group.edge * (2.0F * inverse)))) * visible.y;
                    const Dual<2> mounded = mound(x, float2(size.y * stretch.y, size.y)) * within;
                    const Dual<2> spared = -(exp(-(squared(x * inverse) + squared(y * inverse))) * within);
                    const Dual<2> along = x * spared;
                    const Dual<2> across = y * spared;
                    return Follicle_relief{
                        {held.at.point + float3(along.value, across.value, 0.0F), held.at.dx + float3(along.slope.x, across.slope.x, 0.0F), held.at.dy + float3(along.slope.y, across.slope.y, 0.0F)},
                        open.height + mounded * (set.rise * size.y),
                        open.openness,
                        metal::max(held.raised, mounded.value * set.stain)
                    };
                };
                return visible.y > 0.0F ? swollen() : open;
            };
            return own.w >= set.closed && size.x > 0.0F ? grown() : held;
        });
    };
    const Follicle_relief found = metal::any(seen > 0.0F) ? stood() : before;
    const float crowd = count * (1.0F - set.closed) * M_PI_F / (set.groups.pitch[0] * set.groups.pitch[1] * skin.width);
    const float2 covered = metal::min(crowd * radii * radii * stretch, 1.0F);
    const float2 unresolved = covered * (1.0F - seen * seen);
    return with<&Follicle_relief::height>(found, found.height + skin.at.hidden(metal::dot(unresolved, float2(set.depth * set.depth, set.rise * set.rise))));
}

// --- [HIDE]

inline auto material_sueding::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state napped = nap(held);
    const auto raised = [&] {
        const Strand_guide lie = straight_guide(held.stock, nap.direction);
        const Strand_sample found = fibers(matting * nap.clump > 0.0F ? lie.steered(undulation(held.stock, float3(nap.clump), branch(nap.seed, 3U)) * matting) : lie);
        const float lit = 1.0F - gap * (1.0F - found.coverage() * (found.order > 0.0F ? found.order : 0.5F));
        return napped.raised(found.height).with<&Surface_state::surface, &Surface_state::local_visibility>(roughened(napped.surface, found.spread, held.stock), napped.local_visibility * lit);
    };
    return fibers.density > 0.0F ? raised() : napped;
}

inline auto material_hide::operator()(const Surface_state held) const -> Surface_state {
    const Pelt_coordinates skin = anatomy.mapped(held.stock, branch(seed, 0U));
    const Follicle_relief hairs = fold(Steps<material_follicle_kinds>(), Follicle_relief{skin.at}, [&](const uint kind, const Follicle_relief before) {
        return follicles[kind].members > 0U && follicles[kind].groups.laid() ? sample_follicles(follicles[kind], skin, before, branch(seed, 1U + kind)) : before;
    });
    const Crease_relief bent = folds.formed() ? sample_creases(folds, hairs.at) : Crease_relief{};
    const Crease_relief cells = grain.formed() ? sample_creases(grain, hairs.at, skin.width) : Crease_relief{};
    const Strand_sample healed = scars(straight_guide(skin.at, 0.0F));
    const float left = healed.clear * (1.0F - sueding.sanding);
    const float open = metal::max3(bent.openness, cells.openness, hairs.openness) * left;
    const auto surface =
        with<&metal_surface_properties::roughness, &metal_surface_properties::diffuse_roughness>(surfaced(body, held.surface), metal::mix(body.roughness, 1.0F, matting * open), diffuse_roughness);
    return held.raised((hairs.height - (bent.depth + cells.depth) * (1.0F - hairs.raised)) * left + healed.height)
               .with<&Surface_state::surface, &Surface_state::pores, &Surface_state::wear, &Surface_state::edge, &Surface_state::local_visibility>(roughened(surface, healed.spread, held.stock),
                   metal::mix(1.0F - uptake, 1.0F, metal::max(open, sueding.sanding)),
                   metal::max(folds.strain * bent.openness, grain.strain * cells.openness) * left,
                   max(cells.edge, bent.edge),
                   held.local_visibility * (1.0F - hairs.raised * left))
           >> sueding;
}

// --- [REPTILE]

inline auto material_reptile::operator()(const Surface_state held) const -> Surface_state {
    const auto scaled = [&] {
        const float pixel = held.stock.footprint();
        const Pelt_coordinates skin = anatomy.mapped(held.stock, branch(seed, 0U));
        const Scale_relief scale = scales.grown(skin, branch(seed, 1U));
        const Row_element member = scale.member;
        const auto sensed = [&] {
            const float2 center = member.half_extent * float2(organ_place) * float2(1.0F, 2.0F * member.draw.y - 1.0F);
            return mound<2>(length(member.along - center.x, member.across - center.y), organ, pixel) * -organ;
        };
        const Dual<2> cleft = slit > 0.0F ? mound(member.across, slit, pixel) * (skin.kept() * scale.face.value) : Dual<2>();
        const Dual<2> ridge = keel > 0.0F ? mound(member.across, keel_width, pixel) * (keel * skin.kept()) : Dual<2>();
        const Dual<2> sense = member.draw.z < organ_share * float(organ > 0.0F) ? sensed() : Dual<2>();
        const Surface_location own{float3(member.along.value + member.draw.x, member.across.value + member.draw.y, 0.0F), skin.at.dx, skin.at.dy};
        const Crease_relief lined = wrinkles.formed() ? sample_creases(wrinkles, own) : Crease_relief{};

        const auto marked = [&](const float3 bare) {
            const Surface_location middle{skin.at.point - float3(member.along.value, member.across.value, 0.0F), skin.at.dx, skin.at.dy};
            const float distance = marking.scatter * normal_quantile(member.draw.x) - sample_creases(marking.figure, middle).edge.value - 0.5F * marking.band;
            const float beside = float(distance >= 0.0F && distance < marking.rim_width);
            return metal::mix(metal::mix(bare, float3(marking.rim), beside * marking.rim_strength), float3(marking.color), float(distance < 0.0F) * marking.strength);
        };
        const float narrow = metal::min(member.half_extent.x, member.half_extent.y);
        const float edged = shading * metal::exp(-metal::max(member.edge.value, 0.0F) / (metal::max(rim, FLT_EPSILON) * narrow));
        const float shade = metal::exp(variety * scale.seen * normal_quantile(member.draw.w));
        const float3 tone = tinted(marking.band > 0.0F ? marked(float3(plate.color)) : float3(plate.color), float3(shade)) * ((1.0F - edged) * (1.0F - stain * cleft.value));
        const auto horn = with<&metal_surface_properties::base, &metal_surface_properties::subsurface, &metal_surface_properties::haze, &metal_surface_properties::haze_spread>(
            surfaced(plate, held.surface), float4(tone, 1.0F), float4(tone, plate.scattering), haze, haze_spread);
        return held.raised(scale.height + ((ridge + sense - lined.depth) * scale.face - cleft * slit) * scale.seen)
            .with<&Surface_state::surface, &Surface_state::pores, &Surface_state::edge, &Surface_state::element, &Surface_state::constituent>(
                phase_mixed(horn, surfaced(hinge, held.surface), scale.bare),
                metal::max(1.0F - scale.face.value, lined.openness),
                -member.edge,
                member.element,
                held.constituent + uint(scale.bare > 0.5F));
    };
    return scales.rows.laid() ? scaled() : held.with<&Surface_state::surface>(surfaced(plate, held.surface));
}

#endif
