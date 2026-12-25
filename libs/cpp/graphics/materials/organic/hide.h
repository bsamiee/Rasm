#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../stage.h"
#include "../structure/fractures.h"
#include "../structure/nap.h"
#include "../structure/relief.h"
#include "../structure/strands.h"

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

    auto mapped(const Surface_location at, const uint seed) const -> struct Pelted;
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

    auto nearest(const struct Pelted skin, const float corner, const uint seed) const -> struct Row_member;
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
    auto grown(const struct Pelted at, const uint seed) const -> struct Scale_relief;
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

struct Pelted {
    material_pelt body;
    Surface_location at;
    float tilt;
    float counted;
    float width;
    float region;

    auto kept() const -> float { return metal::min(width * width, 1.0F); }
};

struct Row_member {
    Dual<2> along;
    Dual<2> across;
    Dual<2> edge;
    float2 half_extent;
    float rear;
    float4 draw;
    uint element;
};

struct Scale_relief {
    Row_member member;
    Dual<2> height;
    Dual<2> face;
    float seen;
    float bare;
};

struct Creased {
    Dual<2> depth = 0.0F;
    Dual<2> edge = -FLT_MAX;
    Dual<2> most = INFINITY;
    float openness = 0.0F;
    float seen = 1.0F;
    uint element = 0U;
};

struct Haired {
    Surface_location at;
    Dual<2> height = 0.0F;
    float openness = 0.0F;
    float raised = 0.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SECTIONS]

static inline auto folded(const Dual<2> distance, const float reach, const float fullness, const float pixel) -> Dual<2> {
    constexpr float faded = 32.0F;
    const auto fallen = [&] { return exp(-powr(min(sqrt(distance * distance + 0.25F * pixel * pixel) * (1.0F / reach), metal::powr(faded, 1.0F / fullness)), fullness)); };
    return metal::min(reach, fullness) > 0.0F ? fallen() : Dual<2>(0.0F);
}

static inline auto unresolved(const float lost) -> Dual<2> { return {0.0F, 0.0F, metal::float2x2(0.0F), 0.0F, lost}; }

static inline auto dimmed(const metal_surface_properties surface, const float kept) -> metal_surface_properties {
    const auto lit = [&](const float4 color) { return float4(color.rgb * kept, color.a); };
    return with<&metal_surface_properties::base, &metal_surface_properties::subsurface, &metal_surface_properties::fuzz>(surface, lit(surface.base), lit(surface.subsurface), lit(surface.fuzz));
}

// --- [PELT]

inline auto material_pelt::widened(const float counted) const -> float {
    const float rate = 0.5F * flank * (2.0F + flank) / metal::max(transition, FLT_EPSILON);
    return metal::clamp(1.0F + rate * (metal::abs(counted) - breadth), 1.0F + metal::min(flank, 0.0F), 1.0F + metal::max(flank, 0.0F));
}

inline auto material_pelt::mapped(const Surface_location at, const uint seed) const -> Pelted {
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
    const Dual<2> secant = sqrt(1.0F + turned * turned);
    const Dual<2> along = lane(forward) * (1.0F / (1.0F + stretch)) + aside * (turned / (1.0F + secant));
    const float away = metal::abs(aside.value);
    const float changed = metal::saturate((away - breadth) / metal::max(transition, FLT_EPSILON));
    const float width = metal::sqrt(1.0F + flank * (2.0F + flank) * changed);
    const float counted = metal::min(away, breadth) + 2.0F * transition * changed / (1.0F + width) + metal::max(away - breadth - transition, 0.0F) / (1.0F + flank);
    return {*this, {float3(along.value, aside.value, at.point.z), float3(along.slope.x, aside.slope.x, at.dx.z), float3(along.slope.y, aside.slope.y, at.dy.z)}, turned.value / secant.value, metal::copysign(counted, aside.value), width, lie.standard().w};
}

// --- [ROWS]

inline auto material_rows::nearest(const Pelted skin, const float corner, const uint seed) const -> Row_member {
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
    const auto measured = [&](const float level, const float2 rate) -> Dual<2> { return Dual<2>(level, skin.at.differential(float3(rate, 0.0F))) * safe_div(1.0F, metal::length(float2(rate.x, rate.y + rate.x * skin.tilt))); };
    const float2 outward = climb(home);
    const float2 parting = outward - climb(rivals.second);
    const Dual<2> border = measured(radius(rivals.second) - radius(home), -parting);
    const Dual<2> rim = measured(metal::exp2((1.0F - 2.0F * nesting - corner * open) / power) - radius(home), -outward);
    const bool drawn_back = corner > 0.0F && rim.value < border.value;
    return {{home.offset.x, skin.at.differential(float3(1.0F, 0.0F, 0.0F))}, {home.offset.y, skin.at.differential(float3(0.0F, 1.0F, 0.0F))}, drawn_back ? rim : border, home.half_extent, safe_normalize(drawn_back ? outward : parting).x, unit_draws(pcg(home.words)), home.words.x};
}

// --- [SCALES]

inline auto material_scales::grown(const Pelted at, const uint seed) const -> Scale_relief {
    const float pixel = at.at.footprint();
    const Row_member member = rows.nearest(at, corner, seed);
    const float narrow = metal::min(member.half_extent.x, member.half_extent.y);
    const float seen = noise_visibility(pixel / narrow);
    const float half_width = 0.5F * valley;
    const Dual<2> fold = folded(max(member.edge, 0.0F), half_width * metal::exp2(-lap * member.rear) * metal::powr(M_LN2_F, -safe_div(1.0F, fullness)), fullness, pixel);
    const float2 leaned = tilt * normal_quantile(member.draw.xy);
    const float2 plate = metal::saturate(1.0F - skin / member.half_extent);
    const float lost = safe_div(depth * depth, half_width * narrow) * (1.0F - noise_visibility(pixel / valley)) * pixel * pixel;
    return {member, ((1.0F - fold) * (member.along * leaned.x + member.across * leaned.y) - fold * depth) * seen + unresolved(lost), 1.0F - fold, seen, metal::mix(1.0F - plate.x * plate.y, coverage(member.edge - skin).value * float(skin > 0.0F), seen)};
}

// --- [CREASES]

static inline auto creased(const material_creases set, const Surface_location at, const float coarseness = 1.0F) -> Creased {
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
    const auto met = [&](const Fracture found, const Creased held) {
        const float formed = lines.share < 1.0F ? openness(frame, found.name) : 1.0F;
        const float open = reached * formed * metal::smoothstep(opening_up.x * least, opening_up.y * least, found.length);
        const float standard = M_SQRT1_2_F * (normal_quantile(unit_draws(uint2(found.name << 16U)).x) + frame.texture);
        const float across = safe_normalize(found.gradient).x;
        const float width = found.opening * lognormal(lines.aperture_spread, standard) * metal::mix(1.0F, across * across, lines.bias);
        const float reach = metal::max(metal::min(0.5F * width, found.limit), FLT_MIN);
        const Dual<2> distance = frame.measured(found.distance, found.gradient);
        const Dual<2> peak = min(open * metal::abs(set.steepness) * reach, held.most);
        const Dual<2> section = folded(distance, reach, set.fullness, pixel);
        return Creased{max(held.depth, peak * section), open > 0.5F ? max(held.edge, -distance) : held.edge, min(held.most, peak + distance * set.ending), metal::max(held.openness, open * section.value)};
    };
    const Divided<Creased> grown = lines.divisions > 0U ? network(lines, frame, Creased{}, met) : Divided<Creased>{Piece{}, Creased{}};
    const Creased whole = fold(Steps<material_fracture_sheets>(lines.sheets), grown.state, [&](const uint generation, const Creased held) {
        return sheets(lines, frame, generation, Creased{held.depth, held.edge, INFINITY, held.openness}, met);
    });
    const float youngest = lines.aperture * metal::powr(metal::exp2(-0.5F * float(lines.divisions)), lines.scaling);
    const float lost = reached * lines.share * set.steepness * set.steepness * metal::min(youngest / finest, 1.0F) * (1.0F - noise_visibility(pixel / metal::max(youngest, FLT_MIN))) * pixel * pixel;
    return {whole.depth * metal::copysign(1.0F, set.steepness) + unresolved(lost), whole.edge, whole.most, whole.openness, noise_visibility(pixel / finest), grown.piece.identity};
}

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
        const Creased found = creased(creases, held.stock);
        return engraved(pressed, -found.depth, found.edge, found.openness);
    };
    return creases.formed() ? wrinkled() : pressed;
}

// --- [FOLLICLES]

static inline auto haired(const material_follicles set, const Pelted skin, const Haired before, const uint seed) -> Haired {
    const float pixel = skin.at.footprint();
    const float widest = metal::max(set.nodule, set.radius * (1.0F + set.slant));
    const float seen = noise_visibility(0.5F * pixel / widest);
    const float count = float(set.members);
    const auto stood = [&] {
        const Row_member group = set.groups.nearest(skin, 0.0F, seed);
        const float living = set.bald > 0.0F ? metal::smoothstep(0.0F, metal::max(set.thinning, FLT_EPSILON), skin.region - normal_quantile(set.bald)) : 1.0F;
        const uint4 words = pcg(uint4(group.element, seed, 0U, 0U));
        return fold(Steps<material_follicle_members>(set.members), before, [&](const uint member, const Haired held) {
            const float4 own = unit_draws(pcg(words + member));
            const float rank = float(member) - 0.5F * (count - 1.0F);
            const float2 lined(-set.arch * metal::abs(rank), rank);
            const float2 ringed = bearing(math_tau * (group.draw.z + float(member) / count)) * (0.5F / metal::sin(M_PI_F / metal::max(count, 2.0F)) * float(set.members > 1U));
            const float2 center = set.spacing * (metal::mix(lined, ringed, set.gathering) + set.scatter * (own.xy - 0.5F));
            const float size = living * lognormal(set.radius_spread, normal_quantile(own.z));
            const Dual<2> x = group.along - center.x;
            const Dual<2> y = group.across - center.y;
            const auto grown = [&] {
                const float radius = set.radius * size;
                const float swelling = set.nodule * size;
                const auto mound = [&](const Dual<2> along, const float2 radii) {
                    const Dual<2> squared = along * along * (1.0F / (radii.x * radii.x)) + y * y * (1.0F / (radii.y * radii.y));
                    return exp(-(squared * squared));
                };
                const float2 mouth(radius * (1.0F + set.slant), radius);
                const Dual<2> from = x + set.lean * swelling;
                const Dual<2> hole = mound(from, mouth) * (set.lid > 0.0F ? 1.0F - mound(from - 2.0F * (1.0F - set.lid) * mouth.x, mouth) : Dual<2>(1.0F));
                const Haired open{held.at, held.height - hole * (set.depth * radius * seen), metal::max(held.openness, hole.value * seen), held.raised};
                const auto swollen = [&] {
                    const float close = 1.0F / (swelling * swelling);
                    const Dual<2> within = 1.0F - exp(-(group.edge * group.edge) * (4.0F * close));
                    const Dual<2> mounded = mound(x, float2(1.0F + set.oval, 1.0F) * swelling) * within * seen;
                    const Dual<2> spared = -(exp(-(x * x + y * y) * close) * within);
                    const Dual<2> along = x * spared;
                    const Dual<2> across = y * spared;
                    return Haired{{held.at.point + float3(along.value, across.value, 0.0F), held.at.dx + float3(along.slope.x, across.slope.x, 0.0F), held.at.dy + float3(along.slope.y, across.slope.y, 0.0F)},
                        open.height + mounded * (set.rise * swelling), open.openness, metal::max(held.raised, mounded.value * set.stain)};
                };
                return swelling > 0.0F ? swollen() : open;
            };
            return own.w >= set.closed && size * set.radius > 0.0F ? grown() : held;
        });
    };
    const Haired found = seen > 0.0F ? stood() : before;
    const float crowd = count * (1.0F - set.closed) * M_PI_F / (set.groups.pitch[0] * set.groups.pitch[1] * skin.width);
    const float2 covered = metal::min(crowd * float2(set.radius * set.radius * (1.0F + set.slant), set.nodule * set.nodule * (1.0F + set.oval)), 1.0F);
    return with<&Haired::height>(found, found.height + skin.at.hidden(metal::dot(covered, float2(set.depth * set.depth, set.rise * set.rise)), seen));
}

// --- [HIDE]

inline auto material_sueding::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state napped = nap(held);
    const auto raised = [&] {
        const Strand_guide lie = straight_guide(held.stock, nap.direction);
        const Strand_sample found = fibers(matting > 0.0F ? lie.steered(undulation(held.stock, float3(nap.clump), branch(nap.seed, 3U)) * matting) : lie);
        const float lit = 1.0F - gap * (1.0F - found.coverage() * found.order);
        return napped.raised(found.height).with<&Surface_state::surface>(dimmed(roughened(napped.surface, found.spread, held.stock), lit));
    };
    return fibers.density > 0.0F ? raised() : napped;
}

inline auto material_hide::operator()(const Surface_state held) const -> Surface_state {
    const Pelted skin = anatomy.mapped(held.stock, branch(seed, 0U));
    const Haired hairs = fold(Steps<material_follicle_kinds>(), Haired{skin.at}, [&](const uint kind, const Haired before) {
        return follicles[kind].members > 0U && follicles[kind].groups.laid() ? haired(follicles[kind], skin, before, branch(seed, 1U + kind)) : before;
    });
    const Creased bent = folds.formed() ? creased(folds, hairs.at) : Creased{};
    const Creased cells = grain.formed() ? creased(grain, hairs.at, skin.width) : Creased{};
    const Strand_sample healed = scars.density > 0.0F ? scars(straight_guide(skin.at, 0.0F)) : empty_strands();
    const float left = healed.clear * (1.0F - sueding.sanding);
    const float open = metal::max3(bent.openness, cells.openness, hairs.openness) * left;
    const auto surface = with<&metal_surface_properties::roughness, &metal_surface_properties::diffuse_roughness>(surfaced(body, held.surface), metal::mix(body.roughness, 1.0F, matting * open), diffuse_roughness);
    return held.raised((hairs.height - (bent.depth + cells.depth) * (1.0F - hairs.raised)) * left + healed.height)
               .with<&Surface_state::surface, &Surface_state::pores, &Surface_state::wear, &Surface_state::edge>(
                   dimmed(surface, 1.0F - hairs.raised * left), metal::mix(1.0F - uptake, 1.0F, metal::max(open, sueding.sanding)), metal::max(folds.strain * bent.openness, grain.strain * cells.openness) * left, max(cells.edge, bent.edge))
           >> sueding;
}

// --- [REPTILE]

inline auto material_reptile::operator()(const Surface_state held) const -> Surface_state {
    const auto scaled = [&] {
        const float pixel = held.stock.footprint();
        const Pelted skin = anatomy.mapped(held.stock, branch(seed, 0U));
        const Scale_relief scale = scales.grown(skin, branch(seed, 1U));
        const Row_member member = scale.member;
        const auto sensed = [&] {
            const float2 center = member.half_extent * float2(organ_place) * float2(1.0F, 2.0F * member.draw.y - 1.0F);
            return mound<2>(length(member.along - center.x, member.across - center.y), organ, pixel) * -organ;
        };
        const Dual<2> cleft = slit > 0.0F ? mound(member.across, slit, pixel) * (skin.kept() * scale.face.value) : Dual<2>();
        const Dual<2> ridge = keel > 0.0F ? mound(member.across, keel_width, pixel) * (keel * skin.kept()) : Dual<2>();
        const Dual<2> sense = member.draw.z < organ_share * float(organ > 0.0F) ? sensed() : Dual<2>();
        const Surface_location own{float3(member.along.value + member.draw.x, member.across.value + member.draw.y, 0.0F), skin.at.dx, skin.at.dy};
        const Creased lined = wrinkles.formed() ? creased(wrinkles, own) : Creased{};

        const auto marked = [&](const float3 bare) {
            const Surface_location middle{skin.at.point - float3(member.along.value, member.across.value, 0.0F), skin.at.dx, skin.at.dy};
            const float distance = marking.scatter * normal_quantile(member.draw.x) - creased(marking.figure, middle).edge.value - 0.5F * marking.band;
            const float beside = float(distance >= 0.0F && distance < marking.rim_width);
            return metal::mix(metal::mix(bare, float3(marking.rim), beside * marking.rim_strength), float3(marking.color), float(distance < 0.0F) * marking.strength);
        };
        const float narrow = metal::min(member.half_extent.x, member.half_extent.y);
        const float edged = shading * metal::exp(-metal::max(member.edge.value, 0.0F) / (metal::max(rim, FLT_EPSILON) * narrow));
        const float shade = metal::exp(variety * scale.seen * normal_quantile(member.draw.w)) * (1.0F - edged) * (1.0F - stain * cleft.value);
        const float3 tone = (marking.band > 0.0F ? marked(float3(plate.color)) : float3(plate.color)) * shade;
        const auto horn = with<&metal_surface_properties::base, &metal_surface_properties::subsurface, &metal_surface_properties::haze, &metal_surface_properties::haze_spread>(surfaced(plate, held.surface), float4(tone, 1.0F), float4(tone, plate.scattering), haze, haze_spread);
        return held.raised(scale.height + ((ridge + sense - lined.depth) * scale.face - cleft * slit) * scale.seen)
            .with<&Surface_state::surface, &Surface_state::pores, &Surface_state::edge, &Surface_state::element, &Surface_state::constituent>(
                phase_mixed(horn, surfaced(hinge, held.surface), scale.bare), metal::max(1.0F - scale.face.value, lined.openness), -member.edge, member.element, held.constituent + uint(scale.bare > 0.5F));
    };
    return scales.rows.laid() ? scaled() : held.with<&Surface_state::surface>(surfaced(plate, held.surface));
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

// --- [CREASES]

PRESET material_fracture_walls material_fracture_walls_grain = {.amplitude = 0.0005F, .reach = 0.006F, .hurst = 0.7F, .ductility = 1.0F};
PRESET material_fracture_walls material_fracture_walls_fold = {.amplitude = 0.004F, .reach = 0.03F, .hurst = 0.8F, .ductility = 1.0F};

PRESET material_creases material_creases_pebble = {
    .lines = {.walls = material_fracture_walls_grain, .across = 0.03F, .along = 0.045F, .turn = 0.45F, .spread = 0.4F, .bend = 0.4F, .share = 1.0F, .aperture = 0.0008F, .aperture_spread = 0.25F, .scaling = 0.16F, .zone = 0.08F, .divisions = 8U, .division = 1.0F, .seed = 1U},
    .steepness = 0.75F, .fullness = 1.0F, .ending = 0.3F, .shortest = 0.7F, .strain = 0.25F, .coarsening = 1.1F
};
PRESET material_creases material_creases_fine = {
    .lines = {.walls = material_fracture_walls_grain, .across = 0.02F, .along = 0.035F, .turn = 0.6F, .spread = 0.5F, .bend = 0.3F, .share = 1.0F, .aperture = 0.00024F, .aperture_spread = 0.4F, .scaling = 0.12F, .zone = 0.05F, .divisions = 11U, .division = 1.0F, .seed = 2U},
    .steepness = 0.55F, .fullness = 1.0F, .ending = 0.15F, .shortest = 0.7F, .strain = 0.1F, .coarsening = 1.2F
};
PRESET material_creases material_creases_long = {
    .lines = {.walls = material_fracture_walls_grain, .across = 0.012F, .along = 0.04F, .turn = 0.3F, .spread = 0.6F, .bend = 0.4F, .share = 1.0F, .aperture = 0.0006F, .aperture_spread = 0.4F, .scaling = 0.2F, .bias = 0.4F, .zone = 0.05F, .divisions = 8U, .division = 1.0F, .seed = 3U},
    .steepness = 0.5F, .fullness = 1.1F, .ending = 0.12F, .shortest = 0.7F, .strain = 0.3F, .coarsening = 1.0F
};
PRESET material_creases material_creases_crossed = {
    .lines = {.walls = material_fracture_walls_grain, .across = 0.006F, .along = 0.02F, .attitude = {.strike = 0.8F}, .turn = 0.7F, .spread = 0.8F, .bend = 0.3F, .share = 0.8F, .aperture = 0.0004F, .aperture_spread = 0.5F, .scaling = 0.2F, .divisions = 6U, .division = 1.0F, .sheets = 2U, .ratio = 0.6F, .taper = 0.7F, .seed = 6U},
    .steepness = 0.4F, .fullness = 1.0F, .ending = 0.1F, .shortest = 0.7F, .strain = 0.2F
};
PRESET material_creases material_creases_folded = {
    .lines = {.walls = material_fracture_walls_fold, .across = 0.024F, .along = 0.04F, .attitude = {.strike = 1.3F}, .turn = 0.45F, .spread = 0.6F, .bend = 0.5F, .share = 0.95F, .aperture = 0.0006F, .aperture_spread = 0.45F, .scaling = 0.2F, .divisions = 8U, .division = 1.0F, .seed = 4U},
    .steepness = 0.45F, .fullness = 0.9F, .ending = 0.05F, .shortest = 0.7F, .strain = 1.0F, .gathered = 0.33F, .band = {0.12F, 0.032F}, .fraying = 0.4F
};
PRESET material_creases material_creases_horn = {
    .lines = {.walls = material_fracture_walls_grain, .across = 0.003F, .along = 0.012F, .turn = 0.2F, .spread = 0.8F, .bend = 0.5F, .share = 0.4F, .aperture = 0.0002F, .aperture_spread = 0.5F, .scaling = 0.4F, .zone = 0.01F, .zoning = 1.0F, .divisions = 4U, .division = 0.8F, .seed = 5U},
    .steepness = 0.12F, .fullness = 1.0F, .ending = 0.03F, .shortest = 0.7F
};

// --- [FOLLICLES]

PRESET material_follicles material_follicles_cattle = {.groups = {.pitch = {0.00023F, 0.00019F}, .stagger = 0.5F, .irregularity = 0.5F}, .members = 1U, .closed = 0.05F, .radius = 0.00002F, .radius_spread = 0.3F, .slant = 0.6F, .depth = 1.2F};
PRESET material_follicles material_follicles_goat_coarse = {.groups = {.pitch = {0.00074F, 0.00062F}, .stagger = 0.5F, .irregularity = 0.35F}, .members = 3U, .spacing = 0.00014F, .arch = 0.35F, .scatter = 0.0875F, .radius = 0.00002F, .radius_spread = 0.2F, .slant = 0.8F, .depth = 1.5F};
PRESET material_follicles material_follicles_goat_fine = {.groups = {.pitch = {0.00074F, 0.00062F}, .stagger = 0.5F, .irregularity = 0.35F}, .members = 7U, .spacing = 0.00006F, .arch = 0.35F, .scatter = 0.0875F, .radius = 0.000011F, .radius_spread = 0.2F, .slant = 0.6F, .depth = 1.2F};
PRESET material_follicles material_follicles_pig = {.groups = {.pitch = {0.0042F, 0.0036F}, .stagger = 0.5F, .irregularity = 0.4F}, .members = 3U, .spacing = 0.0011F, .gathering = 1.0F, .scatter = 0.1F, .closed = 0.07F, .radius = 0.00017F, .radius_spread = 0.3F, .slant = 0.5F, .depth = 0.9F, .nodule = 0.0004F, .rise = 0.05F};
PRESET material_follicles material_follicles_ostrich = {.groups = {.pitch = {0.014F, 0.0078F}, .stagger = 0.5F, .irregularity = 0.3F, .division = 1.0F}, .members = 1U, .bald = 0.15F, .thinning = 0.5F, .closed = 0.03F, .radius = 0.0011F, .radius_spread = 0.12F, .depth = 0.35F, .lid = 0.55F, .nodule = 0.0025F, .rise = 0.11F, .oval = 0.18F, .lean = 0.4F, .stain = 0.45F};

// --- [SUEDING]

PRESET material_sueding material_sueding_suede = {
    .nap = material_nap_suede,
    .fibers = {.length = 0.0005F, .length_spread = 0.7F, .width = 0.00005F, .width_spread = 0.6F, .depth = 0.00003F, .depth_spread = 0.6F, .curvature_spread = 700.0F, .orientation_spread = 0.7F, .density = 1.3F, .density_spread = 0.8F, .taper = 0.8F, .seed = 4U},
    .matting = 0.0002F, .gap = 0.45F, .sanding = 1.0F
};
PRESET material_sueding material_sueding_nubuck = {
    .nap = {.direction = 0.4F, .lean = 0.8F, .disorder = 0.3F, .strokes = 0.5F, .stroke_length = 0.07F, .stroke_width = 0.03F, .length = 0.00008F, .clump = 0.0003F, .hollow = 0.35F, .cover = 0.35F, .seed = 2U},
    .sanding = 0.35F
};

// --- [HIDES]

PRESET material_constituent material_constituent_crust = {.color = {0.42F, 0.27F, 0.16F}, .free_path = {0.0006F, 0.0003F, 0.00015F}, .scattering = 0.25F, .roughness = 0.45F, .ior = 1.5F};
PRESET material_pelt material_pelt_side = {.heading = 0.2F, .softness = 0.7F, .drift = 0.012F, .region = 0.12F};
PRESET material_strands material_strands_scars = {.length = 0.05F, .length_spread = 1.0F, .width = 0.0011F, .width_spread = 0.8F, .depth = 0.00005F, .depth_spread = 0.7F, .curvature_spread = 14.0F, .orientation_spread = 3.0F, .density = 0.012F, .density_spread = 1.0F, .taper = 0.7F, .seed = 8U};

PRESET material_hide material_hide_calf = {.body = material_constituent_crust, .anatomy = material_pelt_side, .folds = material_creases_folded, .grain = material_creases_fine, .follicles = {material_follicles_cattle}, .scars = material_strands_scars, .uptake = 0.6F, .matting = 0.5F, .diffuse_roughness = 0.4F, .seed = 1U};
PRESET material_hide material_hide_cow = {.body = material_constituent_crust, .anatomy = material_pelt_side, .grain = material_creases_pebble, .follicles = {material_follicles_cattle}, .uptake = 0.6F, .matting = 0.55F, .diffuse_roughness = 0.4F, .seed = 2U};
PRESET material_hide material_hide_goat = {.body = material_constituent_crust, .anatomy = material_pelt_side, .grain = material_creases_long, .follicles = {material_follicles_goat_coarse, material_follicles_goat_fine}, .uptake = 0.6F, .matting = 0.5F, .diffuse_roughness = 0.4F, .seed = 3U};
PRESET material_hide material_hide_pig = {.body = material_constituent_crust, .anatomy = material_pelt_side, .grain = material_creases_fine, .follicles = {material_follicles_pig}, .uptake = 0.6F, .matting = 0.5F, .diffuse_roughness = 0.4F, .seed = 4U};
PRESET material_hide material_hide_lamb = {.body = material_constituent_crust, .anatomy = {.heading = 0.2F, .stretch = 0.25F, .softness = 0.7F, .drift = 0.012F, .region = 0.12F}, .folds = material_creases_folded, .grain = material_creases_fine, .uptake = 0.5F, .matting = 0.3F, .diffuse_roughness = 0.4F, .seed = 5U};
PRESET material_hide material_hide_ostrich = {.body = material_constituent_crust, .anatomy = {.heading = 0.2F, .breadth = 0.05F, .transition = 0.18F, .flank = 1.1F, .softness = 0.7F, .drift = 0.012F, .region = 0.15F}, .grain = material_creases_crossed, .follicles = {material_follicles_ostrich}, .uptake = 0.6F, .matting = 0.4F, .diffuse_roughness = 0.4F, .seed = 6U};
PRESET material_hide material_hide_suede = {.body = material_constituent_crust, .sueding = material_sueding_suede, .diffuse_roughness = 1.0F, .seed = 7U};
PRESET material_hide material_hide_nubuck = {.body = material_constituent_crust, .anatomy = material_pelt_side, .folds = material_creases_folded, .grain = material_creases_fine, .follicles = {material_follicles_cattle}, .sueding = material_sueding_nubuck, .uptake = 0.4F, .diffuse_roughness = 0.8F, .seed = 8U};

// --- [REPTILES]

PRESET material_constituent material_constituent_horn = {.color = {0.30F, 0.16F, 0.07F}, .roughness = 0.22F, .ior = 1.55F};
PRESET material_constituent material_constituent_hinge = {.color = {0.50F, 0.34F, 0.20F}, .roughness = 0.55F, .ior = 1.5F};

PRESET material_pelt material_pelt_crocodile_belly = {.heading = 0.06F, .spine = 0.1F, .breadth = 0.07F, .transition = 0.09F, .flank = -0.57F, .bow = 3.0F, .softness = 0.7F, .drift = 0.005F, .region = 0.12F};
PRESET material_scales material_scales_crocodile_belly = {.rows = {.pitch = {0.019F, 0.014F}, .shuffle = 1.0F, .irregularity = 0.2F, .division = 1.15F, .squareness = 0.75F}, .valley = 0.0013F, .depth = 0.0005F, .fullness = 1.3F, .corner = 0.6F, .skin = 0.00018F, .tilt = 0.015F};

PRESET material_reptile material_reptile_crocodile_belly = {
    .plate = material_constituent_horn, .hinge = material_constituent_hinge, .anatomy = material_pelt_crocodile_belly, .scales = material_scales_crocodile_belly,
    .wrinkles = material_creases_horn, .organ = 0.0005F, .organ_place = {0.72F, 0.25F}, .organ_share = 0.85F, .shading = 0.25F, .rim = 0.25F, .variety = 0.06F, .seed = 1U
};
PRESET material_reptile material_reptile_crocodile_back = {
    .plate = material_constituent_horn, .hinge = material_constituent_hinge,
    .anatomy = {.heading = 0.06F, .spine = 0.1F, .breadth = 0.04F, .transition = 0.07F, .flank = -0.68F, .bow = 1.5F, .softness = 0.7F, .drift = 0.004F, .region = 0.12F},
    .scales = {.rows = {.pitch = {0.028F, 0.022F}, .shuffle = 0.15F, .irregularity = 0.12F, .division = 1.8F, .squareness = 0.6F}, .valley = 0.0028F, .depth = 0.0016F, .fullness = 1.2F, .corner = 0.6F, .skin = 0.0004F, .tilt = 0.03F},
    .wrinkles = material_creases_horn, .keel = 0.0028F, .keel_width = 0.0035F, .slit = 0.0007F, .stain = 0.85F, .shading = 0.35F, .rim = 0.25F, .variety = 0.08F, .seed = 2U
};
PRESET material_reptile material_reptile_python = {
    .plate = {.color = {0.50F, 0.42F, 0.30F}, .roughness = 0.3F, .ior = 1.55F}, .hinge = material_constituent_hinge,
    .anatomy = {.heading = 0.1F, .spine = 0.1F, .breadth = 0.02F, .transition = 0.13F, .flank = 0.7F, .softness = 0.7F, .drift = 0.01F, .region = 0.3F},
    .scales = {.rows = {.pitch = {0.0029F, 0.0045F}, .nesting = 0.5F, .stagger = 0.5F, .irregularity = 0.12F}, .valley = 0.0009F, .depth = 0.0003F, .fullness = 1.4F, .corner = 0.6F, .lap = 0.9F, .skin = 0.0003F, .tilt = 0.02F},
    .wrinkles = material_creases_horn,
    .marking = {.color = {0.035F, 0.025F, 0.018F}, .strength = 0.92F, .rim = {0.50F, 0.30F, 0.09F}, .rim_strength = 0.75F, .figure = {.lines = {.walls = material_fracture_walls_fold, .across = 0.12F, .along = 0.17F, .turn = 0.7F, .spread = 0.5F, .bend = 0.6F, .share = 1.0F, .aperture = 0.001F, .divisions = 2U, .division = 0.8F, .seed = 5U}, .shortest = 0.7F}, .band = 0.018F, .rim_width = 0.0045F, .scatter = 0.0018F},
    .shading = 0.35F, .rim = 0.25F, .variety = 0.12F, .seed = 3U
};
PRESET material_reptile material_reptile_lizard = {
    .plate = material_constituent_horn, .hinge = material_constituent_hinge,
    .anatomy = {.heading = 0.08F, .spine = 0.1F, .breadth = 0.04F, .transition = 0.1F, .flank = -0.3F, .softness = 0.7F, .drift = 0.01F, .region = 0.2F},
    .scales = {.rows = {.pitch = {0.0025F, 0.0017F}, .stagger = 0.5F, .irregularity = 0.12F, .squareness = 0.5F}, .valley = 0.0006F, .depth = 0.0002F, .fullness = 1.1F, .corner = 0.6F, .skin = 0.00008F, .tilt = 0.03F},
    .shading = 0.3F, .rim = 0.25F, .variety = 0.1F, .seed = 4U
};

// --- [PLATES]

PRESET material_emboss material_emboss_haircell = {.creases = material_creases_fine, .flattening = 0.6F, .seed = 1U};
PRESET material_emboss material_emboss_saffiano = {
    .anatomy = {.heading = 0.7854F},
    .scales = {.rows = {.pitch = {0.0011F, 0.0011F}, .irregularity = 0.05F, .squareness = 0.8F}, .valley = 0.00022F, .depth = 0.00008F, .fullness = 1.4F, .tilt = 0.02F},
    .flattening = 0.9F, .seed = 2U
};
PRESET material_emboss material_emboss_crocodile = {.anatomy = material_pelt_crocodile_belly, .scales = material_scales_crocodile_belly, .flattening = 0.8F, .seed = 3U};
