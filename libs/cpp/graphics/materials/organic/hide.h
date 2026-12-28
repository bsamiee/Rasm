#pragma once

#include "graphics/materials/coatings/dye.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/materials/structure/nap.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/structure/relief.h"
#include "graphics/shading/fields/coverage.h"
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

    auto parts(const float width) const -> float { return metal::max(metal::rint(safe_div(pitch.x, pitch.y * width * division)), 1.0F); }

    auto nearest(const struct Pelt_coordinates skin, const float corner, const uint seed) const -> struct Row_element;
#endif
} material_rows;

typedef struct material_creases {
    material_fracture_network lines MEANING("Order the creases formed in, each ending on an older one, their opening being the width of a crease");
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
#ifdef __METAL_VERSION__
    template <typename Finish>
    auto over(const Surface_state held, const Dual<2> wear, const Finish finish) const -> Surface_state;
#endif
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
#ifdef __METAL_VERSION__
    auto brushed(const Surface_state held) const -> Surface_state;
#endif
    STAGE
} material_sueding;

typedef struct ROLE(substance, 0.1F) material_hide {
    material_constituent body MEANING("Tanned fiber before any dye");
    material_pelt anatomy;
    material_creases folds MEANING("Creases bending left");
    material_creases grain MEANING("Creases the skin grew with");
    material_follicles follicles MEANING("Coarse hairs, then fine ones")[material_follicle_kinds];
    material_strands scars MEANING("Healed cuts, where no grain grew back");
    material_dye drum MEANING("Dye the hide takes through the grain before sanding");
    material_sueding sueding;
    float uptake PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Porosity of open creases and follicles above that of the domes");
    float matting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Gloss creases and follicles lose against the domes");
    float diffuse_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Flattening of the body's falloff, as open fiber turns light back") USUAL(0.2F, 1.0F);
    uint32_t seed MEANING("Draw of the hide");
#ifdef __METAL_VERSION__
    template <typename Finish>
    auto over(const Surface_state held, const Finish finish) const -> Surface_state;
#endif
    STAGE
} material_hide;

typedef struct material_marking_pattern {
    material_fracture_network lines MEANING("Network the marking follows");
    float shortest PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Shortest line that carries the marking, over the width of the finest cell") USUAL(0.4F, 1.0F);
    float coarsening PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Doublings of cell size between the finest and coarsest patches of the marking") USUAL(0.0F, 2.0F);
    float gathered PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the skin under bands of markings, 0 for markings all over") USUAL(0.0F, 0.5F);
    packed_float2 band PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length and width of such a band, along the set and across it") USUAL(0.015F, 0.15F);
    float fraying PARAMETER(parameter_unit_one, 0.01F, 2.0F, "Border over which such a band thins out, over the deviation between places") USUAL(0.2F, 0.8F);
} material_marking_pattern;

typedef struct material_marking {
    packed_float3 color COLOR("Color of the marked scales, linear Rec.709");
    float strength PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Strength of the marking");
    packed_float3 rim COLOR("Color of the scales beside them, linear Rec.709");
    float rim_strength PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Strength of that rim");
    material_marking_pattern figure;
    float band PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Total width the marking extends beyond both sides of a line opening, 0 for none");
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
    Dual<2> along;
    Dual<2> across;
    Dual<2> tilt;
    Dual<2> counted;
    Dual<2> width;
    Dual<2> region;
    Dual<2> pixel;

    auto kept() const -> Dual<2> { return min(squared(width), 1.0F); }
};

struct Row_element {
    Dual<2> along;
    Dual<2> across;
    Dual<2> edge;
    float2 half_extent;
    Dual<2> rear;
    float4 draw;
    uint element;
};

struct Scale_relief {
    Row_element member;
    Dual<2> height;
    Dual<2> face;
    Dual<2> openness;
    Dual<2> seen;
    Dual<2> bare;
};

struct Crease_relief {
    Dual<2> depth = 0.0F;
    Dual<2> edge = -FLT_MAX;
    Dual<2> openness = 0.0F;
    float seen = 1.0F;
    uint element = 0U;
};

struct Crease_field {
    struct Boundary {
        Dual<2> edge = -FLT_MAX;
        metal::array<Differential, 3> normal{};

        auto direction() const -> Dual_vector<3, 2> { return {{{normal[0].field(), normal[1].field(), normal[2].field()}}}; }
    };

    struct Junction {
        Boundary boundary;
        Dual<2> portion;
    };

    Fracture_frame frame;
    Dual<2> reached;
    Dual<2> least;
    float finest;
    float share;

    auto opened(const Fracture& found) const -> Dual<2> {
        constexpr float2 opening_up(0.8F, 1.2F);
        const Dual<2> formed = share < 1.0F ? openness(frame, found.name) : 1.0F;
        return formed * smoothstep(opening_up.x, opening_up.y, found.span / least);
    }

    auto half_opening(const material_fracture_network& lines, const Fracture& found) const -> Dual<2> {
        const Dual<2> width = found.opening * frame.opening_factor(lines, found.name) * mix(1.0F, squared(found.direction()[0]), lines.bias);
        return max(min(0.5F * width, found.limit), 0.0F);
    }

    static auto joined(const Boundary& held, const Fracture& found, const Dual<2>& next, const float radius) -> Junction {
        const auto facing = [](const Dual<2>& level, const Dual_vector<3, 2>& direction) { return Boundary{level, {{direction[0], direction[1], direction[2]}}}; };
        const auto second = found.direction();
        const Junction straight = next.value > held.edge.value ? Junction{facing(next, second), 1.0F} : Junction{held, 0.0F};
        const auto corner = [&] {
            const auto first = held.direction();
            const Dual<2> cosine = dot(first, second);
            const Dual<2> square = (1.0F - cosine) * (1.0F + cosine);
            const Dual<2> x = radius + held.edge;
            const Dual<2> y = radius + next;
            const Dual<2> along = y - cosine * x;
            const Dual<2> across = x - cosine * y;
            const auto arc = [&] {
                const Dual<2> near = max(x, y);
                const Dual<2> side = min(along, across) / sqrt(square);
                const Dual<2> lift = side * (side / (length(near, side) + near));
                const auto radial = first * across + second * along;
                const auto boundary = facing(straight.boundary.edge + lift, radial * safe_div(1.0F, length(radial)));
                return Junction{boundary, smoothstep(0.0F, 1.0F, along / (along + across))};
            };
            return square.value > FLT_EPSILON && metal::min(along.value, across.value) > 0.0F ? arc() : straight;
        };
        return radius > 0.0F && held.edge.value + next.value > -2.0F * radius ? corner() : straight;
    }
};

struct Follicle_relief {
    Dual<2> along;
    Dual<2> across;
    Dual<2> height = 0.0F;
    Dual<2> openness = 0.0F;
    Dual<2> raised = 0.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PROFILES]

static inline auto crease_profile(const Dual<2> distance, const Dual<2> reach, const float fullness, const Dual<2> pixel, const float decay = 1.0F) -> Dual<2> {
    constexpr float faded = 32.0F;
    const auto fallen = [&] {
        const Dual<2> span = length(distance, 0.5F * pixel);
        const auto profile = [&] {
            const Dual<2> power = fullness * (log(span) - log(reach));
            return exp(-decay * exp(min(power, metal::log(faded / decay))));
        };
        return span.value > 0.0F ? profile() : Dual<2>(1.0F);
    };
    return metal::min(reach.value, fullness) > 0.0F ? fallen() : Dual<2>();
}

static inline auto unresolved(const float lost) -> Dual<2> { return {0.0F, 0.0F, metal::float2x2(0.0F), 0.0F, lost}; }

// --- [COORDINATES]

static inline auto pelt_location(const Dual<2> x, const Dual<2> y, const Surface_location at) -> Surface_location {
    return {float3(x.value, y.value, at.point.z), float3(x.slope.x, y.slope.x, at.dx.z), float3(x.slope.y, y.slope.y, at.dy.z)};
}

static inline auto pelt_span(const Dual<2> x, const Dual<2> y, const Surface_location at) -> Dual<2> {
    const float2 z(at.dx.z, at.dy.z);
    const auto metric = [&](const int i, const int j) { return gradient(x)[i] * gradient(x)[j] + gradient(y)[i] * gradient(y)[j] + z[i] * z[j]; };
    const Dual<2> a = metric(0, 0);
    const Dual<2> c = metric(1, 1);
    return sqrt(0.5F * (a + c + length(a - c, 2.0F * metric(0, 1))));
}

inline auto material_pelt::widened(const float counted) const -> float {
    const float beyond = metal::abs(counted) - breadth;
    return 1.0F + flank * metal::saturate(safe_div((1.0F + 0.5F * flank) * beyond, transition, float(beyond > 0.0F)));
}

inline auto material_pelt::mapped(const Surface_location at, const uint seed) const -> Pelt_coordinates {
    constexpr uint octaves = 3U;
    const Wander lie = drift > 0.0F ? wander<octaves>(at.point, region, softness, 1.0F, at.footprint(), seed) : Wander{};
    const float2 forward = bearing(heading);
    const Dual<2> x = along(lie.relief(0), at).without_unresolved_variance() * drift;
    const Dual<2> y = along(lie.relief(1), at).without_unresolved_variance() * drift;
    const auto lane = [&](const float2 axis) { return plane_axis(at, axis) + x * axis.x + y * axis.y; };
    const Dual<2> aside = (lane(float2(-forward.y, forward.x)) - spine) * metal::sqrt(1.0F + stretch);
    const Dual<2> turned = aside * bow;
    const Dual<2> secant = sqrt(1.0F + squared(turned));
    const Dual<2> lengthwise = lane(forward) * (1.0F / (1.0F + stretch)) + aside * (turned / (1.0F + secant));
    const float side = metal::copysign(1.0F, aside.value);
    const Dual<2> away = side * aside;
    const Dual<2> beyond = max(0.0F, away - breadth);
    const Dual<2> band = min(beyond, transition);
    const Dual<2> width = sqrt(1.0F + flank * (2.0F + flank) * safe_div(band, transition, float(beyond.value > 0.0F)));
    const Dual<2> counted = min(away, breadth) + 2.0F * band / (1.0F + width) + (beyond - band) / (1.0F + flank);
    return {
        *this,
        pelt_location(lengthwise, aside, at),
        lengthwise,
        aside,
        turned / secant,
        side * counted,
        width,
        lie.uneven(3, at).standard.without_unresolved_variance(),
        pelt_span(lengthwise, aside, at)
    };
}

// --- [CELL_PLACEMENT]

inline auto material_rows::nearest(const Pelt_coordinates skin, const float corner, const uint seed) const -> Row_element {
    constexpr uint neighbors = 9U;

    struct Contour {
        Dual<2> along;
        Dual<2> across;
        Dual<2> radius;
        Dual_vector<2, 2> outward;
    };

    struct Candidate {
        float2 offset;
        float2 half_extent;
        uint4 words;
        float radius;
        float2 outward;
    };

    struct Boundary {
        Candidate neighbor;
        float squared_gap = INFINITY;
    };

    const float2 spaced(pitch);
    const float2 point(skin.along.value, skin.counted.value);
    const float2 block = metal::floor(point / spaced);
    const float2 local = metal::fma(-block, spaced, point);
    const float2 place = local / spaced;
    const Dual<2> open = 1.0F - squareness * skin.kept();
    const Dual<2> power = 2.0F / open;
    const auto contour = [&](const float2 offset, const float2 half_extent) __attribute__((always_inline)) {
        const Dual<2> x = skin.along.mapped(offset.x, 1.0F);
        const Dual<2> y = skin.counted.mapped(offset.y, 1.0F) * (0.5F * skin.width + half_extent.y / spaced.y);
        const Dual<2> u = x / half_extent.x;
        const Dual<2> v = y / half_extent.y;
        const bool across = metal::abs(v.value) > metal::abs(u.value);
        const Dual<2> major = across ? v : u;
        const Dual<2> ratio = safe_div(across ? u : v, major);
        const Dual<2> side = power.value == 2.0F ? ratio : ratio.value != 0.0F ? ratio * exp((power - 2.0F) * log(abs(ratio))) : Dual<2>();
        const Dual<2> sum = 1.0F + ratio * side;
        const Dual<2> norm = exp(0.5F * open * log(sum));
        const Dual<2> primary = metal::sign(major.value) * norm / sum;
        const Dual<2> secondary = primary * side;
        return Contour{x, y, abs(major) * norm, {{{(across ? secondary : primary) / half_extent.x, (across ? primary : secondary) / half_extent.y}}}};
    };
    const auto shifted = [&](const float line) { return metal::fract(stagger * line + shuffle * unit_draws(int2(int(line), 0), seed).x); };
    const auto width_at = [&](const float column) { return skin.body.widened((block.y + column) * spaced.y); };
    const auto split = [&](const float column) { return parts(width_at(column)); };
    const float3 shifts(shifted(block.x - 1.0F), shifted(block.x), shifted(block.x + 1.0F));
    const auto placed = [&](const uint index) {
        const float aside = float(index % 3U) - 1.0F;
        const float near = split(metal::floor(place.y - shifts.y) + aside + 0.5F + shifts.y);
        const float step = metal::floor(place.x * near) + float(index / 3U) - 1.0F;
        const float turn = float(step >= near) - float(step < 0.0F);
        const float line = block.x + turn;
        const float shift = shifts[int(turn) + 1];
        const float column = metal::floor(place.y - shift) + aside;
        const float middle = column + 0.5F + shift;
        const float count = turn == 0.0F ? near : split(middle);
        const float part = turn < 0.0F ? count - 1.0F : turn > 0.0F ? 0.0F : step;
        const uint4 words = hashed(int4(int(line), int(block.y + column), int(part), 0), seed);
        const float2 stray = irregularity * (unit_draws(words).xy - 0.5F);
        const float alternate = (metal::fract(stagger * (line * (count - 1.0F) + part)) - 0.5F * stagger) * float(count > 1.0F);
        const float2 center(turn + (part + 0.5F + stray.x) / count, middle + alternate + stray.y);
        const float width = width_at(center.y);
        const float2 half_extent = 0.5F * float2(spaced.x / (count * (1.0F - nesting)), width * spaced.y);
        const float2 offset = metal::fma(-center, spaced, local);
        const Contour shape = contour(offset, half_extent);
        return Candidate{offset, half_extent, words, shape.radius.value, shape.outward.value()};
    };
    const auto cells = collected(placed, metal::make_integer_sequence<uint, neighbors>{});
    const Candidate first = unrolled<1, int(neighbors)>(cells[0], [&](const int index, const Candidate best) {
        const Candidate cell = cells[uint(index)];
        return cell.radius < best.radius ? cell : best;
    });
    const Boundary closest = unrolled<0, int(neighbors)>(Boundary{first}, [&](const int index, const Boundary best) {
        const Candidate cell = cells[uint(index)];
        const float2 relative = first.outward - cell.outward;
        const float2 normal(relative.x, relative.y + relative.x * skin.tilt.value);
        const float lead = cell.radius - first.radius;
        const float gap = safe_div(lead * lead, metal::length_squared(normal), INFINITY);
        return gap < best.squared_gap ? Boundary{cell, gap} : best;
    });

    const auto measured = [&](const Dual<2> level, const Dual_vector<2, 2> rate) { return safe_div(level, length(rate[0], rate[1] + rate[0] * skin.tilt)); };
    const Contour home = contour(first.offset, first.half_extent);
    const Contour next = contour(closest.neighbor.offset, closest.neighbor.half_extent);
    const auto parting = home.outward - next.outward;
    const Dual<2> border = measured(next.radius - home.radius, parting);
    const Dual<2> rim = measured(exp(0.5F * M_LN2_F * open * (1.0F - 2.0F * nesting - corner * open)) - home.radius, home.outward);
    const bool drawn_back = corner > 0.0F && first.radius > 0.0F && rim.value < border.value;
    const auto facing = drawn_back ? home.outward : parting;
    return {home.along, home.across, drawn_back ? rim : border, first.half_extent, safe_div(facing[0], length(facing)), unit_draws(pcg(first.words)), first.words.x};
}

// --- [SCALES]

inline auto material_scales::grown(const Pelt_coordinates coordinates, const uint seed) const -> Scale_relief {
    const Dual<2> pixel = coordinates.pixel;
    const Row_element member = rows.nearest(coordinates, corner, seed);
    const float narrow = metal::min(member.half_extent.x, member.half_extent.y);
    const Dual<2> seen = frequency_clamp(pixel / narrow);
    const float half_width = 0.5F * valley;
    const Dual<2> distance = max(member.edge, 0.0F);
    const Dual<2> inside = smoothstep(0.0F, 0.5F, safe_div(distance, pixel, float(distance.value > 0.0F)));
    const Dual<2> reach = half_width * exp(-M_LN2_F * lap * member.rear * inside);
    const Dual<2> fold = crease_profile(distance, reach, fullness, pixel, M_LN2_F);
    const Dual<2> face = (1.0F - fold) * inside;
    const float2 leaned = tilt * normal_quantile(member.draw.xy);
    const float2 plate = metal::saturate(1.0F - skin / member.half_extent);
    const Dual<2> bare = skin > 0.0F ? mix(1.0F - plate.x * plate.y, coverage(member.edge - skin), seen) : Dual<2>();
    const float lost = safe_div(depth * depth, half_width * narrow) * (1.0F - frequency_clamp(safe_div(pixel.value, valley, 1.0F))) * pixel.value * pixel.value;
    return {member, (face * (member.along * leaned.x + member.across * leaned.y) - fold * depth) * seen + unresolved(lost), face, max(fold, bare), seen, bare};
}

// --- [CREASES]

template <typename Pattern>
static inline auto crease_field(const Pattern& set, const Surface_location at, const Dual<2> coarseness, const Dual<2> pixel) -> Crease_field {
    constexpr uint band_octaves = 2U;
    const auto& lines = set.lines;
    const float finest = metal::sqrt(lines.across * lines.along * metal::exp2(-float(lines.divisions)));
    const float footprint = metal::is_same_v<Pattern, material_creases> ? 0.5F * finest : pixel.value;
    const Fracture_frame frame = framed(material_fractures{.network = lines}, at, 0.0F, footprint);
    const float2 band(set.band);
    const float narrow = metal::min(band.x, band.y);
    const auto banded = [&] {
        const Dual<2> blur = pixel / narrow;
        const Dual_vector<3, 2> bands{{{frame.projected(frame.at.y, float3(0.0F, 1.0F, 0.0F)) / band.x, frame.projected(frame.at.x, float3(1.0F, 0.0F, 0.0F)) / band.y, {}}}};
        const Wander grain = wander<band_octaves>(bands.value(), 1.0F, brownian, 1.0F, blur.value, branch(lines.seed, 3U));
        const Dual<2> standard = (composed<2>(grain.relief(0), bands) + blur.mapped(0.0F, grain.blur_rate.x)) / grain.deviation;
        const Dual<2> share = saturate(0.5F + (standard + normal_quantile(set.gathered)) / metal::max(set.fraying, FLT_EPSILON));
        return mix(set.gathered, share, blur.mapped(grain.seen, grain.seen_rate));
    };
    const Dual<2> reached = set.gathered <= 0.0F || set.gathered >= 1.0F ? 1.0F : narrow > 2.0F * pixel.value ? banded() : Dual<2>(set.gathered);
    const Dual<2> least = max(set.shortest * finest * coarseness * exp(M_LN2_F * set.coarsening * saturate(0.5F + 0.5F * frame.gathering.standard)), FLT_EPSILON);
    return {frame, reached, least, finest, lines.share};
}

static inline auto sample_creases(const material_creases& set, const Surface_location at, const Dual<2> coarseness = 1.0F, const Dual<2> span = 0.0F) -> Crease_relief {
    struct Profile {
        Dual<2> reach;
        Dual<2> peak;
        Dual<2> opening;
    };

    struct Trace {
        Dual<2> depth;
        Dual<2> most = INFINITY;
        Dual<2> openness;
        Crease_field::Boundary boundary;
        Profile nearest;
    };

    const auto& lines = set.lines;
    const Dual<2> pixel = span.value > 0.0F ? span : Dual<2>(metal::max(at.footprint(), FLT_MIN));
    const Crease_field field = crease_field(set, at, coarseness, pixel);
    const auto met = [&](const Fracture& found, const Trace& held, const float radius) {
        const Dual<2> open = field.reached * field.opened(found);
        const Dual<2> reach = field.half_opening(lines, found);
        const Dual<2> distance = field.frame.measured(found);
        const Dual<2> peak = min(open * metal::abs(set.steepness) * reach, held.most);
        const Profile current{reach, peak, open};
        const auto joint = open.value > 0.5F ? Crease_field::joined(held.boundary, found, -distance, radius) : Crease_field::Junction{held.boundary, 0.0F};
        const Dual<2> limit = min(held.most, peak + distance * set.ending);
        const auto pressed = [&](const Profile& profile, const Dual<2>& away, const Trace& previous) {
            const Dual<2> depth = profile.peak * crease_profile(away, profile.reach, set.fullness, pixel);
            const Dual<2> breadth = length(profile.reach, 0.5F * pixel);
            const Dual<2> exposed = profile.opening * safe_div(profile.reach, breadth) * crease_profile(away, breadth, set.fullness, 0.0F);
            return Trace{max(previous.depth, depth), limit, max(previous.openness, exposed), joint.boundary, joint.portion.value > 0.0F ? profile : held.nearest};
        };
        const Trace straight = pressed(current, distance, held);
        const auto rounded = [&] {
            const Profile corner{mix(held.nearest.reach, reach, joint.portion), mix(held.nearest.peak, peak, joint.portion), mix(held.nearest.opening, open, joint.portion)};
            return pressed(corner, max(-joint.boundary.edge, 0.0F), straight);
        };
        return joint.portion.value > 0.0F && joint.portion.value < 1.0F ? rounded() : straight;
    };
    const auto grown = network(lines, field.frame, Trace{}, [&](const Fracture& found, const Trace& held) { return met(found, held, lines.rounding * found.span); });
    const auto crossed = [&](const Fracture& found, const Trace& held) { return met(found, held, 0.0F); };
    const Trace whole = fold(Steps<material_fracture_sheets>(lines.sheets), grown.state, [&](const uint generation, const Trace& held) {
        return sheets(lines, field.frame, generation, with<&Trace::most>(held, INFINITY), crossed);
    });
    const float youngest = lines.aperture * metal::powr(metal::exp2(-0.5F * float(lines.divisions)), lines.scaling);
    const float lost = field.reached.value * lines.share * set.steepness * set.steepness * metal::min(safe_div(youngest, field.finest), 1.0F)
                       * (1.0F - frequency_clamp(safe_div(pixel.value, youngest, 1.0F))) * pixel.value * pixel.value;
    return {
        whole.depth * metal::copysign(1.0F, set.steepness) + unresolved(lost), whole.boundary.edge, whole.openness, frequency_clamp(safe_div(pixel.value, field.finest, 1.0F)), grown.piece.identity
    };
}

// --- [EMBOSSING]

template <typename Finish>
inline auto material_emboss::over(const Surface_state held, const Dual<2> wear, const Finish finish) const -> Surface_state {
    const float kept = 1.0F - flattening;
    const Surface_state ironed = held.with<&Surface_state::height, &Surface_state::coat, &Surface_state::pores>(held.height * kept, held.coat * kept, held.pores * kept);
    const auto engraved = [&](const Surface_state plate, const Dual<2> rise, const Dual<2> edge, const Dual<2> openness) {
        return plate.raised(rise).with<&Surface_state::pores, &Surface_state::edge>(max(plate.pores, openness), max(plate.edge, edge));
    };
    const auto scaled = [&] {
        const Scale_relief found = scales.grown(anatomy.mapped(held.stock, branch(seed, 0U)), branch(seed, 1U));
        return engraved(ironed, found.height, -found.member.edge, found.openness).template with<&Surface_state::element>(found.member.element);
    };
    const Surface_state stamped = scales.valley * scales.fullness > 0.0F && scales.rows.laid() ? scaled() : ironed;
    const Crease_relief found = creases.formed() ? sample_creases(creases, held.stock) : Crease_relief{};
    const Dual<2> strained = max(wear, creases.strain * found.openness);
    return finish(engraved(stamped, -found.depth, found.edge, found.openness).template with<&Surface_state::wear>(strained.value), strained);
}

inline auto material_emboss::operator()(const Surface_state held) const -> Surface_state {
    return over(held, held.wear, [](const Surface_state pressed, const Dual<2>) { return pressed; });
}

// --- [FOLLICLES]

static inline auto sample_follicles(const material_follicles set, const Pelt_coordinates skin, const Follicle_relief before, const uint seed) -> Follicle_relief {
    const auto thinned = [&] { return smoothstep(0.0F, metal::max(set.thinning, FLT_EPSILON), skin.region - normal_quantile(set.bald)); };
    const Dual<2> living = set.bald >= 1.0F ? Dual<2>() : set.bald > 0.0F ? thinned() : 1.0F;
    const float2 radii(set.radius, set.nodule);
    const float2 stretch = 1.0F + float2(set.slant, set.oval);
    const auto visibility = [&](const Dual<2> extent) { return extent.value > 0.5F * skin.pixel.value ? frequency_clamp(0.5F * skin.pixel / extent) : Dual<2>(); };
    const Dual<2> pores = visibility(living * (radii.x * stretch.x));
    const Dual<2> nodules = visibility(living * (radii.y * stretch.y));
    const float pitch = set.groups.pitch.x / set.groups.parts(skin.width.value);
    const Dual<2> width = set.groups.pitch.y * skin.width;
    const Dual<2> groups = visibility(0.5F * min(width, pitch));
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
            const Dual<2> size = living * lognormal(set.radius_spread, normal_quantile(own.z));
            const Dual<2> radius = size * set.radius;
            const Dual<2> nodule = size * set.nodule;
            const Dual<2> x = group.along - center.x;
            const Dual<2> y = group.across - center.y;
            const auto grown = [&] {
                const Dual<2> visible = visibility(radius * stretch.x);
                const Dual<2> raised = visibility(nodule * stretch.y);
                const auto mound = [&](const Dual<2> along, const Dual<2> extent, const float aspect) { return exp(-squared(squared(along / (extent * aspect)) + squared(y / extent))); };
                const auto opened = [&]() -> Follicle_relief {
                    const Dual<2> from = x + set.lean * nodule;
                    const Dual<2> lengthwise = radius * stretch.x;
                    const auto mouth = [&] {
                        const Dual<2> lid = set.lid > 0.0F ? mound(from - 2.0F * (1.0F - set.lid) * lengthwise, radius, stretch.x) : Dual<2>();
                        return mound(from, radius, stretch.x) * (1.0F - lid) * visible;
                    };
                    const Dual<2> hole = visible.value > 0.0F ? mouth() : Dual<2>();
                    const Dual<2> fine = groups * (1.0F - visible) * (1.0F - set.lid);
                    const Dual<2> area = fine.value > 0.0F ? fine * disc_moments(from / lengthwise, y / radius).covered() : Dual<2>();
                    return {held.along, held.across, held.height - hole * (set.depth * radius), max(held.openness, hole + area), held.raised};
                };
                const Follicle_relief open = radius.value > 0.0F ? opened() : held;
                const auto swollen = [&] {
                    const Dual<2> within = (1.0F - exp(-squared(2.0F * group.edge / nodule))) * raised;
                    const Dual<2> mounded = mound(x, nodule, stretch.y) * within;
                    const Dual<2> spared = exp(-(squared(x / nodule) + squared(y / nodule))) * within;
                    return Follicle_relief{held.along - x * spared, held.across - y * spared, open.height + mounded * (set.rise * nodule), open.openness, max(held.raised, mounded * set.stain)};
                };
                return raised.value > 0.0F ? swollen() : open;
            };
            return own.w >= set.closed && metal::max(radius.value, nodule.value) > 0.0F ? grown() : held;
        });
    };
    const Follicle_relief found = living.value > 0.0F && metal::max3(groups.value, pores.value, nodules.value) > 0.0F ? stood() : before;
    const float area = M_PI_F * metal::exp(set.radius_spread * set.radius_spread);
    const Dual<2> crowd = count * (1.0F - set.closed) * area * squared(living) / (pitch * width);
    const float2 covered = metal::min(crowd.value * radii * radii * stretch, 1.0F);
    const float2 unresolved = covered * (1.0F - float2(pores.value * pores.value, nodules.value * nodules.value));
    const Dual<2> mouths = min(crowd * (radii.x * radii.x * stretch.x), 1.0F) * (1.0F - set.lid) * (1.0F - pores) * (1.0F - groups);
    return with<&Follicle_relief::height, &Follicle_relief::openness>(
        found, found.height + skin.at.hidden(metal::dot(unresolved, float2(set.depth * set.depth, set.rise * set.rise))), mix(found.openness, 1.0F, mouths));
}

// --- [HIDE]

inline auto material_sueding::brushed(const Surface_state held) const -> Surface_state {
    const Surface_state napped = nap(held);
    const auto raised = [&] {
        const Strand_guide lie = straight_guide(held.stock, nap.direction);
        const Strand_sample found = fibers.sampled<4U * material_strand_visits>(matting * nap.clump > 0.0F ? lie.steered(undulation(held.stock, float3(nap.clump), branch(nap.seed, 3U)) * matting) : lie);
        const float lit = 1.0F - gap * (1.0F - found.coverage() * (found.order > 0.0F ? found.order : 0.5F));
        return napped.raised(found.height).with<&Surface_state::surface, &Surface_state::local_visibility>(roughened(napped.surface, found.spread, held.stock), napped.local_visibility * lit);
    };
    return fibers.density > 0.0F ? raised() : napped;
}

inline auto material_sueding::operator()(const Surface_state held) const -> Surface_state {
    const float kept = 1.0F - sanding;
    return brushed(
        held.with<&Surface_state::height, &Surface_state::coat, &Surface_state::pores, &Surface_state::wear>(held.height * kept, held.coat * kept, mix(held.pores, 1.0F, sanding), held.wear * kept));
}

template <typename Finish>
inline auto material_hide::over(const Surface_state held, const Finish finish) const -> Surface_state {
    const Pelt_coordinates skin = anatomy.mapped(held.stock, branch(seed, 0U));
    const Follicle_relief hairs = fold(Steps<material_follicle_kinds>(), Follicle_relief{skin.along, skin.across}, [&](const uint kind, const Follicle_relief before) {
        return follicles[kind].members > 0U && follicles[kind].groups.laid() ? sample_follicles(follicles[kind], skin, before, branch(seed, 1U + kind)) : before;
    });
    const Surface_location bent_at = pelt_location(hairs.along, hairs.across, skin.at);
    const Dual<2> pixel = pelt_span(hairs.along, hairs.across, skin.at);
    const Crease_relief bent = folds.formed() ? sample_creases(folds, bent_at, 1.0F, pixel) : Crease_relief{};
    const Crease_relief cells = grain.formed() ? sample_creases(grain, bent_at, skin.width, pixel) : Crease_relief{};
    const Strand_sample healed = scars.sampled<4U * material_strand_visits>(Strand_guide{skin.along, skin.across, false});
    const Dual<2> clear = 1.0F - healed.area();
    const Dual<2> left = clear * (1.0F - sueding.sanding);
    const Dual<2> exposed = max(max(bent.openness, cells.openness), hairs.openness) * clear;
    const Dual<2> open = exposed * (1.0F - sueding.sanding);
    const Dual<2> wear = max(folds.strain * bent.openness, grain.strain * cells.openness) * left;
    const Surface_state stock = held.with<&Surface_state::stock, &Surface_state::surface, &Surface_state::pores>(skin.at, body.surface(held.surface), mix(1.0F - uptake, 1.0F, exposed));
    const auto surface =
        with<&metal_surface_properties::roughness, &metal_surface_properties::diffuse_roughness>(drum(stock).surface, metal::mix(body.roughness, 1.0F, matting * open.value), diffuse_roughness);
    const Surface_state shaped = held.raised(body.relief + (hairs.height - (bent.depth + cells.depth) * (1.0F - hairs.raised)) * left + healed.height);
    const Surface_state dyed =
        shaped.with<&Surface_state::surface, &Surface_state::pores, &Surface_state::wear, &Surface_state::edge, &Surface_state::local_visibility>(roughened(surface, healed.spread, held.stock),
            mix(1.0F - uptake, 1.0F, max(open, sueding.sanding)),
            wear.value,
            max(cells.edge, bent.edge),
            held.local_visibility * (1.0F - hairs.raised.value * left.value));
    return finish(sueding.brushed(dyed), wear);
}

inline auto material_hide::operator()(const Surface_state held) const -> Surface_state {
    return over(held, [](const Surface_state tanned, const Dual<2>) { return tanned; });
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
        const Dual<2> cleft = slit > 0.0F ? mound(member.across, slit, pixel) * (skin.kept() * scale.face) : Dual<2>();
        const Dual<2> ridge = keel > 0.0F ? mound(member.across, keel_width, pixel) * (keel * skin.kept()) : Dual<2>();
        const Dual<2> sense = member.draw.z < organ_share * float(organ > 0.0F) ? sensed() : Dual<2>();
        const Surface_location own = pelt_location(member.along + member.draw.x, member.across + member.draw.y, {});
        const Crease_relief lined = wrinkles.formed() ? sample_creases(wrinkles, own, 1.0F, pelt_span(member.along, member.across, own)) : Crease_relief{};

        const auto marked = [&](const float3 bare) {
            const Surface_location middle{skin.at.point - float3(member.along.value, member.across.value, 0.0F), skin.at.dx, skin.at.dy};
            const float footprint = metal::max3(skin.pixel.value, 2.0F * member.half_extent.x, 2.0F * member.half_extent.y);
            const Crease_field figure = crease_field(marking.figure, middle, 1.0F, footprint);
            const auto nearest = [&](const Fracture& found, const float radius, const Crease_field::Boundary& edge) {
                const auto outline = [&] { return figure.half_opening(marking.figure.lines, found) - figure.frame.measured(found); };
                return figure.opened(found).value > 0.5F ? Crease_field::joined(edge, found, outline(), radius).boundary : edge;
            };
            const auto drawn = fractures(marking.figure.lines, figure.frame, Crease_field::Boundary{}, nearest);
            const float distance = marking.scatter * normal_quantile(member.draw.x) - drawn.state.edge.value - 0.5F * marking.band;
            const float beside = float(distance >= 0.0F && distance < marking.rim_width);
            const float3 pigment = metal::mix(metal::mix(bare, float3(marking.rim), beside * marking.rim_strength), float3(marking.color), float(distance < 0.0F) * marking.strength);
            return metal::mix(bare, pigment, figure.reached.value);
        };
        const float narrow = metal::min(member.half_extent.x, member.half_extent.y);
        const float edged = shading * metal::exp(-metal::max(member.edge.value, 0.0F) / (metal::max(rim, FLT_EPSILON) * narrow));
        const float shade = metal::exp(variety * scale.seen.value * normal_quantile(member.draw.w));
        const float3 tone = tinted(marking.band > 0.0F ? marked(float3(plate.color)) : float3(plate.color), float3(shade)) * ((1.0F - edged) * (1.0F - stain * cleft.value));
        const auto horn = hazed(with<&metal_surface_properties::base, &metal_surface_properties::subsurface>(
            plate.surface(held.surface), float4(tone, 1.0F), float4(tone, plate.scattering)), haze, haze_spread);
        const Dual<2> relief = mix(plate.relief, hinge.relief, scale.bare) + scale.height + ((ridge + sense - lined.depth) * scale.face - cleft * slit) * scale.seen;
        return held.raised(relief).with<&Surface_state::surface, &Surface_state::pores, &Surface_state::wear, &Surface_state::edge, &Surface_state::element, &Surface_state::constituent>(
            phase_mixed(horn, hinge.surface(held.surface), scale.bare.value),
            max(scale.openness, lined.openness),
            metal::max(held.wear, wrinkles.strain * lined.openness.value * scale.face.value * scale.seen.value),
            -member.edge,
            member.element,
            held.constituent + uint(scale.bare.value > 0.5F));
    };
    return scales.rows.laid() ? scaled() : held.raised(plate.relief).with<&Surface_state::surface>(plate.surface(held.surface));
}

#endif
