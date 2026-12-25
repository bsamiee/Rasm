#pragma once

#include "../composition.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_cell_corners = 32, material_cell_units = 16 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_tessellation : uint32_t {
    material_tessellation_cell,
    material_tessellation_ashlar,
    material_tessellation_fan
} material_tessellation;

typedef struct material_cell {
    packed_float3 corners MEANING("Corners of each unit in turn, in modules from x toward y, then the bulge of the side leaving that corner: tangent of a quarter of its arc")[material_cell_corners];
    uint8_t sides MEANING("Corners each unit takes in turn, 2 spanning a rectangle and 0 ending the list")[material_cell_units];
    packed_float3 repeat MEANING("Modules along x after which the cell repeats, then the step along x and y to its next row");
} material_cell;

typedef struct material_tolerance {
    simd_float2 shift PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of a unit's place") USUAL(0.0F, 0.003F);
    simd_float2 size PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of a unit's length and height") USUAL(0.0F, 0.004F);
    simd_float2 tilt PARAMETER(parameter_unit_radian, 0.0F, 0.5F, "Standard deviation of the slope of a unit's face") USUAL(0.0F, 0.02F);
    float turn PARAMETER(parameter_unit_radian, 0.0F, 0.5F, "Standard deviation of a unit's turn in the plane") USUAL(0.0F, 0.01F);
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of how far a unit stands proud") USUAL(0.0F, 0.003F);
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Standard deviation of an outline from its straight line") USUAL(0.0F, 0.002F);
    float reach PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Longest distance between departures of an outline") USUAL(0.01F, 0.1F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Departure each halving of that distance keeps") USUAL(0.3F, 0.7F);
    float drift PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Standard deviation of a whole course from its line") USUAL(0.0F, 0.01F);
    float span PARAMETER(parameter_unit_meter, 0.01F, 100.0F, "Distance between departures of a course") USUAL(0.5F, 3.0F);
} material_tolerance;

typedef struct material_edge_section {
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance from the edge at which the face starts to fall") USUAL(0.0F, 0.01F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Fall of the face at the edge") USUAL(0.0F, 0.01F);
    float fullness PARAMETER(parameter_unit_one, 0.1F, 64.0F, "Exponent of the section: 1 chamfered, 2 eased, more squarer, less coved");
    float corner PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Mean radius of a corner seen from the front, most staying tight and a few lost") USUAL(0.0F, 0.02F);
    float breakage PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of possible break sites along an edge that broke") USUAL(0.0F, 0.4F);
    float break_size PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Radius of the largest break") USUAL(0.002F, 0.02F);
    float break_slope PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Depth of a break over its radius") USUAL(0.2F, 0.6F);
    float break_jag PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of a broken face over the depth of its break") USUAL(0.1F, 0.4F);
    float break_raggedness PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Height each halving keeps on a broken face") USUAL(0.5F, 0.7F);
    uint32_t break_halvings PARAMETER(parameter_unit_one, 0, 6, "Halvings from the largest break to the smallest, twice as many at each");
} material_edge_section;

typedef struct material_joint_section {
    simd_float2 width PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Width between units beside each other and between units above each other") USUAL(0.0F, 0.02F);
    float recess PARAMETER(parameter_unit_meter, -0.02F, 0.2F, "Depth of the joint behind the faces it meets, overfilled below 0") USUAL(0.0F, 0.01F);
    float hollow PARAMETER(parameter_unit_meter, -0.05F, 0.05F, "Further depth at the middle, a bead below 0") USUAL(-0.005F, 0.005F);
    float fullness PARAMETER(parameter_unit_one, 0.1F, 64.0F, "Exponent of the hollow: 1 a V, 2 round, more flatter");
    float splay PARAMETER(parameter_unit_meter, -0.05F, 0.05F, "Fall from the side it sheds toward to the other, struck below 0") USUAL(-0.006F, 0.006F);
    float shed PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the joint sheds water toward");
    float missing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the joint its filling fell out of") USUAL(0.0F, 0.1F);
    float cavity PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Depth left where it fell out") USUAL(0.005F, 0.03F);
    float feather PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Slope at which the filling thins over a unit's face, less smearing it further") USUAL(0.2F, 4.0F);
} material_joint_section;

typedef struct material_units {
    material_cell cell;
    simd_float2 module PARAMETER(parameter_unit_meter, 0.0001F, 100.0F, "Size of one module, a unit with its joint");
    simd_float2 origin PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Place of the first module");
    simd_float2 scatter PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Departure of corners the units share, in modules, neighbors staying joined");
    simd_float2 lap PARAMETER(parameter_unit_radian, -0.5F, 0.5F, "Slope every unit leans at, each lying on the next");
    simd_float4 cut PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Size of the raw block units are cut from, 0 leaving each where it lies");
    material_tolerance tolerance;
    material_edge_section edge;
    material_joint_section joint;
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the whole layout");
    uint32_t turns PARAMETER(parameter_unit_one, 1, 4, "Ways a unit fits its place, each as likely");
    uint32_t divisions PARAMETER(parameter_unit_one, 0, 4, "Halvings of a block of random ashlar") USUAL(0, 2);
    material_tessellation tessellation;
    uint32_t seed MEANING("Draw of the units");
#ifdef __METAL_VERSION__
    auto laid(const struct Surface_state held) const -> struct Laid_unit;
    auto extent(const float2 period) const -> float2;
    auto fitted(const float2 period) const -> float2;
#endif
    STAGE
} material_units;

static_assert(sizeof(material_cell) == 412U && alignof(material_cell) == 4U);
static_assert(sizeof(material_units) == 624U && alignof(material_units) == 16U);

// --- [VALUES] --------------------------------------------------------------------------

// --- [COURSED]

PRESET material_cell material_cell_running = {.corners = {{0.0F, 0.0F, 0.0F}, {1.0F, 1.0F, 0.0F}}, .sides = {2U}, .repeat = {1.0F, 0.5F, 1.0F}};
PRESET material_cell material_cell_third = {.corners = {{0.0F, 0.0F, 0.0F}, {1.0F, 1.0F, 0.0F}}, .sides = {2U}, .repeat = {1.0F, 1.0F / 3.0F, 1.0F}};
PRESET material_cell material_cell_stack = {.corners = {{0.0F, 0.0F, 0.0F}, {1.0F, 1.0F, 0.0F}}, .sides = {2U}, .repeat = {1.0F, 0.0F, 1.0F}};
PRESET material_cell material_cell_header = {.corners = {{0.0F, 0.0F, 0.0F}, {0.5F, 1.0F, 0.0F}}, .sides = {2U}, .repeat = {0.5F, 0.25F, 1.0F}};
PRESET material_cell material_cell_soldier = {.corners = {{0.0F, 0.0F, 0.0F}, {1.0F, 1.0F, 0.0F}, {0.0F, 1.0F, 0.0F}, {1.0F / 3.0F, 4.0F, 0.0F}, {1.0F / 3.0F, 1.0F, 0.0F}, {2.0F / 3.0F, 4.0F, 0.0F}, {2.0F / 3.0F, 1.0F, 0.0F}, {1.0F, 4.0F, 0.0F}},
    .sides = {2U, 2U, 2U, 2U},
    .repeat = {1.0F, 0.5F, 4.0F}};
PRESET material_cell material_cell_flemish = {.corners = {{0.0F, 0.0F, 0.0F}, {1.0F, 1.0F, 0.0F}, {1.0F, 0.0F, 0.0F}, {1.5F, 1.0F, 0.0F}}, .sides = {2U, 2U}, .repeat = {1.5F, 0.75F, 1.0F}};
PRESET material_cell material_cell_monk = {.corners = {{0.0F, 0.0F, 0.0F}, {1.0F, 1.0F, 0.0F}, {1.0F, 0.0F, 0.0F}, {2.0F, 1.0F, 0.0F}, {2.0F, 0.0F, 0.0F}, {2.5F, 1.0F, 0.0F}},
    .sides = {2U, 2U, 2U},
    .repeat = {2.5F, 1.25F, 1.0F}};
PRESET material_cell material_cell_sussex = {.corners = {{0.0F, 0.0F, 0.0F}, {1.0F, 1.0F, 0.0F}, {1.0F, 0.0F, 0.0F}, {2.0F, 1.0F, 0.0F}, {2.0F, 0.0F, 0.0F}, {3.0F, 1.0F, 0.0F}, {3.0F, 0.0F, 0.0F}, {3.5F, 1.0F, 0.0F}},
    .sides = {2U, 2U, 2U, 2U},
    .repeat = {3.5F, 1.75F, 1.0F}};
PRESET material_cell material_cell_english = {.corners = {{0.0F, 0.0F, 0.0F}, {1.0F, 1.0F, 0.0F}, {-0.25F, 1.0F, 0.0F}, {0.25F, 2.0F, 0.0F}, {0.25F, 1.0F, 0.0F}, {0.75F, 2.0F, 0.0F}},
    .sides = {2U, 2U, 2U},
    .repeat = {1.0F, 0.0F, 2.0F}};
PRESET material_cell material_cell_dutch = {.corners = {{0.0F, 0.0F, 0.0F}, {1.0F, 1.0F, 0.0F}, {-0.25F, 1.0F, 0.0F}, {0.25F, 2.0F, 0.0F}, {0.25F, 1.0F, 0.0F}, {0.75F, 2.0F, 0.0F}},
    .sides = {2U, 2U, 2U},
    .repeat = {1.0F, 0.5F, 2.0F}};
PRESET material_cell material_cell_garden = {.corners = {{0.0F, 0.0F, 0.0F}, {1.0F, 1.0F, 0.0F}, {0.5F, 1.0F, 0.0F}, {1.5F, 2.0F, 0.0F}, {0.0F, 2.0F, 0.0F}, {1.0F, 3.0F, 0.0F}, {-0.25F, 3.0F, 0.0F}, {0.25F, 4.0F, 0.0F}, {0.25F, 3.0F, 0.0F}, {0.75F, 4.0F, 0.0F}},
    .sides = {2U, 2U, 2U, 2U, 2U},
    .repeat = {1.0F, 0.0F, 4.0F}};
PRESET material_cell material_cell_common = {.corners = {{0.0F, 0.0F, 0.0F}, {1.0F, 1.0F, 0.0F}, {0.5F, 1.0F, 0.0F}, {1.5F, 2.0F, 0.0F}, {0.0F, 2.0F, 0.0F}, {1.0F, 3.0F, 0.0F}, {0.5F, 3.0F, 0.0F}, {1.5F, 4.0F, 0.0F}, {0.0F, 4.0F, 0.0F}, {1.0F, 5.0F, 0.0F}, {-0.25F, 5.0F, 0.0F}, {0.25F, 6.0F, 0.0F}, {0.25F, 5.0F, 0.0F}, {0.75F, 6.0F, 0.0F}},
    .sides = {2U, 2U, 2U, 2U, 2U, 2U, 2U},
    .repeat = {1.0F, 0.0F, 6.0F}};

// --- [WOVEN]

PRESET material_cell material_cell_herringbone = {.corners = {{0.0F, 0.0F, 0.0F}, {2.0F, 1.0F, 0.0F}, {2.0F, 0.0F, 0.0F}, {3.0F, 2.0F, 0.0F}}, .sides = {2U, 2U}, .repeat = {4.0F, -1.0F, 1.0F}};
PRESET material_cell material_cell_basket = {.corners = {{0.0F, 0.0F, 0.0F}, {2.0F, 1.0F, 0.0F}, {0.0F, 1.0F, 0.0F}, {2.0F, 2.0F, 0.0F}, {2.0F, 0.0F, 0.0F}, {3.0F, 2.0F, 0.0F}, {3.0F, 0.0F, 0.0F}, {4.0F, 2.0F, 0.0F}},
    .sides = {2U, 2U, 2U, 2U},
    .repeat = {4.0F, 2.0F, 2.0F}};
PRESET material_cell material_cell_pinwheel = {.corners = {{0.0F, 0.0F, 0.0F}, {2.0F, 1.0F, 0.0F}, {2.0F, 0.0F, 0.0F}, {3.0F, 2.0F, 0.0F}, {1.0F, 2.0F, 0.0F}, {3.0F, 3.0F, 0.0F}, {0.0F, 1.0F, 0.0F}, {1.0F, 3.0F, 0.0F}, {1.0F, 1.0F, 0.0F}, {2.0F, 2.0F, 0.0F}},
    .sides = {2U, 2U, 2U, 2U, 2U},
    .repeat = {3.0F, 0.0F, 3.0F}};

// --- [POLYGONAL]

PRESET material_cell material_cell_hexagon = {.corners = {{0.0F, 0.0F, 0.0F}, {0.5F, -0.25F, 0.0F}, {1.0F, 0.0F, 0.0F}, {1.0F, 0.75F, 0.0F}, {0.5F, 1.0F, 0.0F}, {0.0F, 0.75F, 0.0F}}, .sides = {6U}, .repeat = {1.0F, 0.5F, 1.0F}};
PRESET material_cell material_cell_rubble = {.corners = {{0.0F, 0.0F, 0.0F}, {0.5F, 0.0F, 0.0F}, {1.0F, 0.0F, 0.0F}, {1.0F, 1.0F, 0.0F}, {0.5F, 1.0F, 0.0F}, {0.0F, 1.0F, 0.0F}}, .sides = {6U}, .repeat = {1.0F, 0.5F, 1.0F}};
PRESET material_cell material_cell_scale = {.corners = {{0.0F, 0.0F, -0.41421356F}, {0.5F, -0.5F, -0.41421356F}, {1.0F, 0.0F, 0.41421356F}, {0.5F, 0.5F, 0.41421356F}}, .sides = {4U}, .repeat = {1.0F, 0.5F, 0.5F}};

// --- [JOINTS]

PRESET material_joint_section material_joint_flush = {.width = {0.01F, 0.01F}, .fullness = 2.0F, .feather = 1.0F};
PRESET material_joint_section material_joint_concave = {.width = {0.01F, 0.01F}, .recess = 0.001F, .hollow = 0.003F, .fullness = 2.0F, .feather = 2.0F};
PRESET material_joint_section material_joint_vee = {.width = {0.01F, 0.01F}, .recess = 0.001F, .hollow = 0.004F, .fullness = 1.0F, .feather = 2.0F};
PRESET material_joint_section material_joint_raked = {.width = {0.01F, 0.01F}, .recess = 0.01F, .fullness = 2.0F, .feather = 4.0F};
PRESET material_joint_section material_joint_weathered = {.width = {0.01F, 0.01F}, .recess = 0.0005F, .fullness = 2.0F, .splay = 0.005F, .shed = 1.5708F, .feather = 2.0F};
PRESET material_joint_section material_joint_struck = {.width = {0.01F, 0.01F}, .recess = 0.0005F, .fullness = 2.0F, .splay = -0.005F, .shed = 1.5708F, .feather = 2.0F};
PRESET material_joint_section material_joint_beaded = {.width = {0.012F, 0.012F}, .recess = 0.005F, .hollow = -0.004F, .fullness = 2.0F, .feather = 4.0F};
PRESET material_joint_section material_joint_open = {.width = {0.005F, 0.005F}, .recess = 0.02F, .fullness = 2.0F, .feather = 64.0F};
PRESET material_joint_section material_joint_lapped = {.recess = 0.0F, .fullness = 2.0F, .feather = 64.0F};

// --- [EDGES]

PRESET material_edge_section material_edge_square = {.fullness = 2.0F};
PRESET material_edge_section material_edge_eased = {.width = 0.002F, .depth = 0.002F, .fullness = 2.0F, .corner = 0.001F};
PRESET material_edge_section material_edge_chamfered = {.width = 0.004F, .depth = 0.004F, .fullness = 1.0F};
PRESET material_edge_section material_edge_tumbled = {.width = 0.012F, .depth = 0.008F, .fullness = 2.0F, .corner = 0.014F, .breakage = 0.45F, .break_size = 0.016F, .break_slope = 0.35F, .break_jag = 0.25F, .break_raggedness = 0.6F, .break_halvings = 3U};
PRESET material_edge_section material_edge_split = {.width = 0.02F, .depth = 0.015F, .fullness = 1.4F, .corner = 0.003F, .breakage = 1.0F, .break_size = 0.045F, .break_slope = 0.4F, .break_jag = 0.25F, .break_raggedness = 0.55F, .break_halvings = 2U};

#ifdef __METAL_VERSION__

#include "../../shading/fields.h"
#include "../../shading/gradient_noise.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float farthest_deviation = 3.0F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Unit_side {
    float reach = INFINITY;
    Dual<2> line = -INFINITY;
    float2 normal = float2(0.0F);
    bool beyond = false;
    uint index = 0U;
};

struct Unit_contour {
    Unit_side first;
    Unit_side second;
    float3 last;
    bool inside;
};

struct Unit {
    Dual<2> edge = INFINITY;
    Dual<2> face;
    float2 normal;
    float2 toward;
    float2 local;
    float2 half_extent;
    Surface_location stock;
    uint key;
};

struct Unit_pair {
    Unit first;
    Unit second;

    auto met(const Unit next) const -> Unit_pair { return next.edge.value < first.edge.value ? Unit_pair{next, first} : next.edge.value < second.edge.value ? Unit_pair{first, next} : *this; }
};

struct Laid_unit {
    Surface_state state;
    Surface_state bed;
    Dual<2> joint;
    float2 local;
    float2 half_extent;

    auto filled(const Surface_state unit, const Surface_state filling) const -> Surface_state {
        const Surface_state bedded = filling.raised(joint);
        return blended(unit, bedded, coverage(unit.coat - bedded.coat));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RELIEF]

static inline auto undulation(const Surface_location at, const float3 pitch, const uint field) -> Dual<2> {
    constexpr float deviation = 0.28F;
    constexpr float slope_energy = 7.32F;
    const Surface_location scaled = at * (1.0F / pitch);
    const float seen = noise_visibility(scaled.footprint());
    const auto drawn = [&] {
        const float4 noise = gradient_noise_slope(scaled.point, field);
        return along(Dual<3>(noise.w, noise.xyz), Surface_location{scaled.point, scaled.dx, scaled.dy}) * (seen / deviation);
    };
    const float3 steepness = 1.0F / (pitch * pitch);
    return (seen > 0.0F ? drawn() : Dual<2>()) + Dual<2>(0.0F, 0.0F, metal::float2x2(0.0F), 0.0F, (1.0F - seen * seen) * slope_energy * metal::max(steepness.x, steepness.y));
}

static inline auto ruggedness(const Surface_location at, const float3 pitch, const float persistence, const uint field) -> Dual<2> {
    constexpr float finest = 24.0F;

    struct Octave {
        Dual<2> rise;
        float amplitude;
        float scale;
    };

    const float resolved = metal::log2(1.0F / metal::max((at * (1.0F / pitch)).footprint(), FLT_MIN));
    return fold(0U, 1U + uint(metal::clamp(metal::ceil(resolved), 0.0F, finest)), 1U, Octave{0.0F, metal::sqrt(1.0F - persistence * persistence), 1.0F}, [&](const uint octave, const Octave held) {
        return Octave{held.rise + undulation(at, pitch * held.scale, branch(field, octave)) * held.amplitude, held.amplitude * persistence, 0.5F * held.scale};
    }).rise;
}

// --- [SECTIONS]

template <typename Section>
static inline auto swept(const Section section, const Dual<2> across) -> Dual<2> {
    const float half_width = 0.5F * metal::max(metal::length(across.slope), FLT_MIN);
    const float3 level(section(across.value - half_width), section(across.value), section(across.value + half_width));
    return across.mapped((level.x + 4.0F * level.y + level.z) / 6.0F, (level.z - level.x) / (2.0F * half_width), 0.0F);
}

static inline auto rounded(const float share, const float fullness) -> float { return 1.0F - metal::powr(metal::max(1.0F - metal::powr(share, fullness), 0.0F), 1.0F / fullness); }

// --- [OUTLINES]

static inline auto unit_side(const float3 from, const float2 to, const float2 at, const float2 dx, const float2 dy, const uint index) -> Unit_side {
    const float2 chord = to - from.xy;
    const float2 offset = at - from.xy;
    const float span = metal::length(chord);
    const float2 heading = chord / span;
    const float2 facing(heading.y, -heading.x);
    const float bulge = from.z;
    const auto sided = [&](const float reach, const float level, const float2 normal, const float bend, const bool beyond) {
        const float2 turn(metal::dot(float2(-normal.y, normal.x), dx), metal::dot(float2(-normal.y, normal.x), dy));
        return Unit_side{reach, Dual<2>(level, float2(metal::dot(normal, dx), metal::dot(normal, dy)), Dual<2>::outer(turn, turn * bend)), normal, beyond, index};
    };
    const auto straight = [&] {
        const float2 nearest = offset - heading * metal::clamp(metal::dot(offset, heading), 0.0F, span);
        return sided(metal::length(nearest), metal::dot(offset, facing), facing, 0.0F, false);
    };
    const auto arced = [&] {
        const float side = metal::copysign(1.0F, bulge);
        const float squared = bulge * bulge;
        const float radius = span * (1.0F + squared) / (4.0F * metal::abs(bulge));
        const float2 spoke = offset - 0.5F * chord + facing * (span * (1.0F - squared) / (4.0F * bulge));
        const float distance = metal::max(metal::length(spoke), FLT_MIN);
        const float2 outward = spoke / distance;
        const bool facing_arc = metal::dot(outward, facing) * side * (1.0F + squared) >= 1.0F - squared;
        const float reach = facing_arc ? metal::abs(distance - radius) : metal::min(metal::length(offset), metal::length(at - to));
        return sided(reach, side * (distance - radius), side * outward, side / distance, distance < radius && metal::dot(offset, facing) * side > 0.0F);
    };
    return span > 0.0F ? bulge == 0.0F ? straight() : arced() : Unit_side{};
}

template <typename Corner>
static inline auto unit_contour(const Corner corner, const uint count, const float2 at, const float2 dx, const float2 dy) -> Unit_contour {
    return fold(0U, count, 1U, Unit_contour{{}, {}, corner(count - 1U), false}, [&](const uint index, const Unit_contour held) {
        const float3 next = corner(index);
        const float3 last = held.last;
        const Unit_side side = unit_side(last, next.xy, at, dx, dy, index);
        const bool crossed = (last.y > at.y) != (next.y > at.y) && at.x < last.x + (at.y - last.y) * (next.x - last.x) / (next.y - last.y);
        const bool nearest = side.reach < held.first.reach;
        return Unit_contour{nearest ? side : held.first, nearest ? held.first : side.reach < held.second.reach ? side : held.second, next, (held.inside != crossed) != side.beyond};
    });
}

// --- [PLACEMENT]

static inline auto swayed(const material_tolerance tolerance, const float2 period, const uint field, const Surface_location at) -> Surface_location {
    constexpr uint waves = 4U;

    struct Sway {
        float2 offset;
        metal::float2x2 strain;
    };

    const auto swing = [&](const uint index, const Sway held) {
        const float4 draw = unit_draws(int4(int(index), 0, 0, 0), field);
        const float2 requested = (2.0F * draw.xy - 1.0F) / tolerance.span;
        const float2 frequency = metal::select(requested, metal::rint(requested * period) / metal::max(period, FLT_MIN), period > 0.0F);
        const float2 turned = bearing(math_tau * (metal::dot(frequency, at.point.xy) + draw.z));
        const float2 rate = math_tau * float2(-turned.y, turned.x);
        return Sway{held.offset + turned, held.strain + metal::float2x2(rate * frequency.x, rate * frequency.y)};
    };
    const auto moved = [&] {
        const Sway sway = fold(0U, waves, 1U, Sway{float2(0.0F), metal::float2x2(0.0F)}, swing);
        const float amplitude = tolerance.drift * metal::sqrt(2.0F / float(waves));
        const auto stretched = [&](const float3 step) { return float3(step.xy + amplitude * (sway.strain * step.xy), step.z); };
        return Surface_location{float3(at.point.xy + amplitude * sway.offset, at.point.z), stretched(at.dx), stretched(at.dy)};
    };
    return tolerance.drift > 0.0F ? moved() : at;
}

struct Unit_layout {
    material_units units;
    float2 module;
    float2 extent;
    Surface_location at;
    float margin;

    static constexpr constant float steps = 48.0F;

    static auto wrapped(const int2 index, const int2 count) -> int2 {
        const int2 rest = index % metal::max(count, 1);
        return metal::select(index, metal::select(rest, rest + count, rest < 0), count > 0);
    }

    auto homed(const float2 middle) const -> float2 {
        const float2 size = extent * module;
        const float2 nudge = 0.5F * module / steps;
        return metal::select(middle, middle - size * metal::floor((middle + nudge) / metal::max(size, FLT_MIN)), size > 0.0F);
    }

    auto near(const float2 middle, const float2 half_extent) const -> bool { return metal::all(metal::abs(at.point.xy - middle) <= half_extent + margin); }

    template <typename Corner>
    auto met(const Unit_pair held, const int4 cell, const Corner corner, const uint count, const float2 middle, const float2 half_extent, const float2 axis, const Unit_side cover = {}) const -> Unit_pair {
        const auto evaluated = [&] {
            const material_tolerance tolerance = units.tolerance;
            const uint4 words = hashed(cell, units.seed);
            const uint4 further = pcg(words);
            const float4 cut = unit_draws(pcg(further));
            const float4 set = normal_quantile(unit_draws(words));
            const float4 leant = normal_quantile(unit_draws(further));
            const float2 slack = 0.5F * units.joint.width;
            const metal::float2x2 turned = rotation(leant.x * tolerance.turn);
            const metal::float2x2 back = metal::transpose(turned);
            const float2 point = back * (at.point.xy - middle - metal::clamp(set.xy * tolerance.shift, -slack, slack));
            const float2 dx = back * at.dx.xy;
            const float2 dy = back * at.dy.xy;

            const Unit_contour contour = unit_contour(corner, count, middle + point, dx, dy);
            const auto inset = [&](const Unit_side side) { return 0.5F * (metal::length(side.normal * units.joint.width) - metal::dot(metal::abs(side.normal), set.zw * tolerance.size)); };
            const float gap = inset(contour.first);
            const Dual<2> first = contour.first.line + gap;
            const Dual<2> second = contour.second.line + inset(contour.second);
            const float ahead = (contour.first.index + 1U) % count == contour.second.index ? 1.0F : (contour.second.index + 1U) % count == contour.first.index ? -1.0F : 0.0F;
            const bool convex = ahead * wedge(contour.first.normal, contour.second.normal) > 0.0F;
            const float side = contour.inside ? -1.0F : 1.0F;
            const Dual<2> plain = contour.first.line.mapped(gap + side * contour.first.reach, side * metal::copysign(1.0F, contour.first.line.value));
            const uint meeting = ahead > 0.0F ? contour.first.index : contour.second.index;
            const float lost = -metal::log(unit_draws(pcg(uint3(words.xy, meeting))).x);
            const float radius = metal::min(units.edge.corner * lost, metal::min(half_extent.x, half_extent.y));
            const Dual<2> cornered = metal::min(first.value, second.value) > -radius ? length(first + radius, second + radius) - radius : max(first, second);
            const Dual<2> edge = max(convex ? cornered : plain, cover.line);

            const metal::float2x2 seated = rotation(math_tau * metal::floor(cut.w * float(units.turns)) / float(units.turns)) * metal::transpose(rotation(axis));
            const auto stocked = [&](const float2 step, const float depth) { return float3(seated * step, depth); };
            const Surface_location stock{stocked(homed(middle) + point, at.point.z) + (cut.xyz - 0.5F) * units.cut.xyz, stocked(dx, at.dx.z), stocked(dy, at.dy.z)};
            const float2 lean = units.lap + leant.yz * tolerance.tilt;
            const float2 normal = cover.line.value >= edge.value ? cover.normal : turned * contour.first.normal;
            const bool wandering = tolerance.wander > 0.0F && edge.value > -margin - units.edge.width - units.edge.break_size;
            const auto outline = [&] { return edge + ruggedness(stock, tolerance.reach, tolerance.raggedness, branch(words.x, 1U)) * tolerance.wander; };
            return held.met({wandering ? outline() : edge,
                Dual<2>(leant.w * tolerance.thickness + metal::dot(lean, point), float2(metal::dot(lean, dx), metal::dot(lean, dy))),
                normal,
                seated * (back * normal),
                seated * point,
                metal::abs(seated[0]) * half_extent.x + metal::abs(seated[1]) * half_extent.y,
                stock,
                words.x});
        };
        return near(middle, half_extent) && cover.line.value < margin ? evaluated() : held;
    }

    auto boxed(const Unit_pair held, const int4 cell, const float2 low, const float2 high) const -> Unit_pair {
        const float2 size = high - low;
        const auto corner = [&](const uint index) { return float3(metal::select(low, high, bool2(((index + 1U) >> 1U) & 1U, index >> 1U)), 0.0F); };
        return met(held, cell, corner, 4U, 0.5F * (low + high), 0.5F * size, size.x >= size.y ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F));
    }

    auto repeated() const -> Unit_pair {
        const material_cell cell = units.cell;
        const auto address = [&](const float2 place, const int kind) { return int4(wrapped(int2(metal::rint(place * steps)), int2(metal::rint(extent * steps))), kind, 0); };
        const auto departed = [&](const float2 place) { return (place + units.scatter * (2.0F * unit_draws(address(place, 1), units.seed).xy - 1.0F)) * module; };

        struct Listed {
            Unit_pair met;
            uint first;
        };

        return fold(0U, uint(material_cell_units), 1U, Listed{{}, 0U}, [&](const uint index, const Listed listed) {
            const uint first = listed.first;
            const uint count = cell.sides[index];
            const auto corner = [&](const uint at_corner) { return float3(cell.corners[first + at_corner]); };
            const float4 bounds = fold(0U, count, 1U, float4(INFINITY, INFINITY, -INFINITY, -INFINITY), [&](const uint at_corner, const float4 box) {
                const float2 place = corner(at_corner).xy;
                return float4(metal::min(box.xy, place), metal::max(box.zw, place));
            });
            const float2 middle = 0.5F * (bounds.xy + bounds.zw);
            const float2 half_extent = 0.5F * (bounds.zw - bounds.xy) + units.scatter;
            const float2 reach = half_extent + margin / module;
            const float2 offset = at.point.xy / module - middle;
            const auto row = [&](const int line, const Unit_pair before) {
                const float along = offset.x - float(line) * cell.repeat[1];
                const auto unit = [&](const int column, const Unit_pair held) {
                    const float2 step = float2(float(column) * cell.repeat[0] + float(line) * cell.repeat[1], float(line) * cell.repeat[2]);
                    const float2 center = middle + step;
                    const int4 name = address(center, 0);
                    const auto spanned = [&] {
                        const float2 low = corner(0U).xy + step;
                        const float2 high = corner(1U).xy + step;
                        return boxed(held,
                            name,
                            float2(departed(float2(low.x, center.y)).x, departed(float2(center.x, low.y)).y),
                            float2(departed(float2(high.x, center.y)).x, departed(float2(center.x, high.y)).y));
                    };
                    const auto outlined = [&] {
                        const auto placed = [&](const uint at_corner) {
                            const float3 held_corner = corner(at_corner);
                            return float3(departed(held_corner.xy + step), held_corner.z);
                        };
                        return met(held, name, placed, count, center * module, half_extent * module, safe_normalize((corner(1U).xy - corner(0U).xy) * module));
                    };
                    return count == 2U ? spanned() : outlined();
                };
                return folded(int(metal::ceil((along - reach.x) / cell.repeat[0])), int(metal::floor((along + reach.x) / cell.repeat[0])), before, unit);
            };
            return Listed{folded(int(metal::ceil((offset.y - reach.y) / cell.repeat[2])), int(metal::floor((offset.y + reach.y) / cell.repeat[2])), listed.met, row), first + count};
        }, [&](const Listed listed) { return listed.first < uint(material_cell_corners); }).met;
    }

    template <typename Step>
    static auto folded(const int first, const int last, const Unit_pair held, const Step step) -> Unit_pair {
        return fold(0U, uint(metal::max(last - first + 1, 0)), 1U, held, [&](const uint index, const Unit_pair state) { return step(first + int(index), state); });
    }

    auto ashlar() const -> Unit_pair {
        const int2 base = int2(metal::floor(at.point.xy / module));
        return fold(0U, 9U, 1U, Unit_pair{}, [&](const uint index, const Unit_pair before) {
            const int2 cell = base + int2(int(index % 3U), int(index / 3U)) - 1;
            const int2 place = wrapped(cell, int2(extent));
            const auto crossing = [&](const int x, const int y) {
                const int2 step(x, y);
                return (float2(cell + step) + units.scatter * (2.0F * unit_draws(int4(wrapped(cell + step, int2(extent)), 0, 1), units.seed).xy - 1.0F)) * module;
            };
            const int odd = (cell.x + cell.y) & 1;
            const float4 block(crossing(0, 1 - odd).x, crossing(odd, 0).y, crossing(1, odd).x, crossing(1 - odd, 1).y);
            const auto leaf = [&](const uint path, const Unit_pair held) {
                struct Part {
                    float4 box;
                    bool whole;
                };

                const Part part = fold(0U, units.divisions, 1U, Part{block, true}, [&](const uint level, const Part parent) {
                    const uint node = (1U << level) + (path & ((1U << level) - 1U));
                    const bool beyond = ((path >> level) & 1U) != 0U;
                    const float2 size = parent.box.zw - parent.box.xy;
                    const float2 draw = unit_draws(int4(place, int(node), 2), units.seed).xy;
                    const bool wide = size.x >= size.y;
                    const bool split = draw.x < 1.0F - safe_div(metal::min(size.x, size.y), metal::max(size.x, size.y));
                    const float2 cut = parent.box.xy + size * (0.5F + 0.5F * units.scatter * (2.0F * draw.y - 1.0F));
                    const float4 lower(parent.box.xy, wide ? cut.x : parent.box.z, wide ? parent.box.w : cut.y);
                    const float4 upper(wide ? cut.x : parent.box.x, wide ? parent.box.y : cut.y, parent.box.zw);
                    return split ? Part{beyond ? upper : lower, parent.whole} : Part{parent.box, parent.whole && !beyond};
                });
                return part.whole ? boxed(held, int4(place, int(path), 3), part.box.xy, part.box.zw) : held;
            };
            return near(0.5F * (block.xy + block.zw), 0.5F * (block.zw - block.xy)) ? fold(0U, 1U << units.divisions, 1U, before, leaf) : before;
        });
    }

    auto fan() const -> Unit_pair {
        const float2 pitch(module.x, 0.5F * module.y);
        const float radius = metal::max(0.5F * pitch.x, pitch.y);
        const float ring = 2.0F * radius / float(metal::max(units.divisions, 1U));
        const float2 place = at.point.xy;
        const auto center = [&](const int line, const int column) { return float2(float(column) + 0.5F * float(line & 1), float(line)) * pitch; };
        const auto nearest = [&](const int line) { return int(metal::rint(place.x / pitch.x - 0.5F * float(line & 1))); };
        const auto rimmed = [&](const int line, const float sign) {
            const float2 spoke = place - center(line, nearest(line));
            const float distance = metal::max(metal::length(spoke), FLT_MIN);
            const float2 outward = sign * spoke / distance;
            const float level = sign * (distance - radius) + 0.5F * metal::length(outward * units.joint.width);
            return Unit_side{0.0F, Dual<2>(level, float2(metal::dot(outward, at.dx.xy), metal::dot(outward, at.dy.xy))), outward, false, 0U};
        };
        const auto outer = [](const Unit_side one, const Unit_side other) { return one.line.value > other.line.value ? one : other; };
        const auto scale = [&](const int line, const Unit_pair before) {
            const Unit_side rim = outer(rimmed(line, 1.0F), outer(rimmed(line + 1, -1.0F), rimmed(line + 2, -1.0F)));
            const int column = nearest(line);
            const float2 tip = center(line, column) + float2(0.0F, radius);
            const float2 spoke = place - tip;
            const float distance = metal::length(spoke);
            const float turn = metal::fract(metal::precise::atan2(spoke.y, spoke.x) / math_tau);
            const int within = int(distance / ring);
            const int toward = metal::fract(distance / ring) < 0.5F ? -1 : 1;
            const auto course = [&](const uint next, const Unit_pair held) {
                const int level = within + int(next) * toward;
                const int count = int(metal::rint(math_tau * (float(level) + 0.5F)));
                const int4 name(wrapped(int2(column, line), int2(extent) * int2(1, 2)), level, 4);
                const float along = metal::fract(turn - unit_draws(name, units.seed).x) * float(count);
                const int beside = metal::fract(along) < 0.5F ? -1 : 1;
                const float bulge = metal::tan(0.25F * math_tau / float(count));
                const auto sett = [&](const uint step, const Unit_pair state) {
                    const int index = int(metal::floor(along)) + int(step) * beside;
                    const auto heading = [&](const float share) { return bearing(math_tau * (turn + (float(index) + share - along) / float(count))); };
                    const auto corner = [&](const uint at_corner) {
                        const bool far = at_corner < 2U;
                        const bool later = at_corner == 1U || at_corner == 2U;
                        return float3(tip + heading(float(later)) * (ring * (float(level) + float(far))), at_corner == 0U ? bulge : at_corner == 2U ? -bulge : 0.0F);
                    };
                    const float2 middle = heading(0.5F);
                    return met(state, int4(name.xy, level, 5 + (index + count) % count), corner, 4U, tip + middle * (ring * (float(level) + 0.5F)), ring, float2(-middle.y, middle.x), rim);
                };
                return level >= 0 ? fold(0U, 2U, 1U, held, sett) : held;
            };
            return rim.line.value < margin ? fold(0U, 2U, 1U, before, course) : before;
        };
        return folded(int(metal::ceil((place.y - radius - margin) / pitch.y)), int(metal::floor((place.y + radius + margin) / pitch.y)), Unit_pair{}, scale);
    }

    auto nearest() const -> Unit_pair {
        switch (units.tessellation) {
        case material_tessellation_cell:
            return repeated();
        case material_tessellation_ashlar:
            return ashlar();
        case material_tessellation_fan:
            return fan();
        }
    }
};

inline auto material_units::extent(const float2 period) const -> float2 {
    constexpr uint longest = 64U;
    const float step = cell.repeat[1] / cell.repeat[0];
    const auto open = [&](const uint rows) { return metal::abs(float(rows) * step - metal::rint(float(rows) * step)) * float(longest) >= 1.0F; };
    const uint rows = fold(1U, longest, 1U, 1U, [](const uint index, const uint) { return index + 1U; }, open);
    const float2 block = tessellation == material_tessellation_cell ? float2(cell.repeat[0], float(rows) * cell.repeat[2]) : float2(tessellation == material_tessellation_ashlar ? 2.0F : 1.0F);
    return angle == 0.0F ? metal::select(float2(0.0F), metal::max(metal::rint(period / (module * block)), 1.0F) * block, period > 0.0F) : float2(0.0F);
}

inline auto material_units::fitted(const float2 period) const -> float2 {
    const float2 modules = extent(period);
    return metal::select(module, period / metal::max(modules, FLT_MIN), modules > 0.0F);
}

// --- [LOSS]

static inline auto broken(const material_edge_section section, const Unit unit) -> Dual<2> {
    struct Break {
        Dual<2> loss;
        float radius;
    };

    const Dual<2> jagged = ruggedness(unit.stock, section.break_size, section.break_raggedness, branch(unit.key, 2U)) * section.break_jag;
    const auto halving = [&](const uint level, const Break held) {
        const float pitch = 2.0F * held.radius;
        const float2 place = unit.stock.point.xy / pitch - 0.5F;
        const float2 corner = metal::floor(place);
        const auto site = [&](const uint index, const Dual<2> loss) {
            const int2 cell = int2(corner) + int2(int(index & 1U), int(index >> 1U));
            const float4 draw = unit_draws(int4(cell, int(level), 3), unit.key);
            const float radius = held.radius * (0.5F + 0.5F * draw.w);
            const float2 offset = place - float2(cell) + 0.5F - draw.xy;
            const Dual<2> x(offset.x * pitch / radius, float2(unit.stock.dx.x, unit.stock.dy.x) / radius);
            const Dual<2> y(offset.y * pitch / radius, float2(unit.stock.dx.y, unit.stock.dy.y) / radius);
            const float distance = unit.edge.value - metal::dot(unit.toward, offset) * pitch;
            const bool lost = draw.z < section.breakage && distance > -0.5F * radius;
            return lost ? max(loss, (1.0F - x * x - y * y + jagged) * (section.break_slope * radius)) : loss;
        };
        return Break{fold(0U, 4U, 1U, held.loss, site), 0.5F * held.radius};
    };
    return fold(0U, section.break_halvings + 1U, 1U, Break{0.0F, section.break_size}, halving).loss;
}

// --- [LAYING]

inline auto material_units::laid(const Surface_state held) const -> Laid_unit {
    const metal::float2x2 turned = metal::transpose(rotation(angle));
    const auto turn = [&](const float3 step) { return float3(turned * step.xy, step.z); };
    const Surface_location place{turn(held.site.point - float3(origin, 0.0F)), turn(held.site.dx), turn(held.site.dy)};
    const Surface_location at = swayed(tolerance, angle == 0.0F ? held.period : float2(0.0F), seed, place);
    const float margin = metal::max(joint.width.x, joint.width.y) + farthest_deviation * (metal::length(tolerance.shift) + metal::length(tolerance.size) + tolerance.wander) + metal::max(at.span().x, at.span().y);
    const Unit_pair pair = Unit_layout{*this, fitted(held.period), extent(held.period), at, margin}.nearest();
    const Unit unit = pair.first;
    const Unit neighbor = pair.second;

    const float below = metal::max(joint.recess, 0.0F) + (joint.missing > 0.0F ? joint.cavity : 0.0F) + metal::abs(joint.hollow) + metal::abs(joint.splay) + edge.depth + tolerance.thickness;
    const auto falling = [section = edge, below](const float across) {
        return across > 0.0F ? -section.depth - below : across > -section.width ? -section.depth * rounded(1.0F + across / section.width, section.fullness) : 0.0F;
    };
    const float reach = metal::max(edge.width, edge.break_size) + metal::length(unit.edge.slope);
    const bool resting = unit.edge.value <= -reach;
    const auto breaking = [&] { return broken(edge, unit); };
    const Dual<2> loss = !resting && edge.breakage > 0.0F ? breaking() : Dual<2>();
    const Dual<2> surface = resting ? unit.face : unit.face + swept(falling, unit.edge) - loss;

    const bool joined = metal::isfinite(neighbor.edge.value);
    const Dual<2> outside = max(unit.edge, 0.0F);
    const Dual<2> opposite = joined ? max(neighbor.edge, 0.0F) : Dual<2>(INFINITY);
    const float wide = outside.value + opposite.value;
    const Dual<2> across = joined && wide > 0.0F ? min(outside / (outside + opposite), 0.5F) * 2.0F : Dual<2>();
    const float facing = metal::dot(unit.normal, bearing(joint.shed));
    const auto hollowed = [section = joint](const float share) { return -section.hollow * (1.0F - metal::powr(metal::clamp(1.0F - share, 0.0F, 1.0F), section.fullness)); };
    const Dual<2> level = joined ? mix(unit.face, neighbor.face, across * 0.5F) : unit.face;
    const Dual<2> section = swept(hollowed, across) - joint.recess - 0.5F * (metal::abs(joint.splay) + joint.splay * facing * (1.0F - across));
    const Dual<2> smear = min(unit.edge, 0.0F) * joint.feather;
    const auto fallen = [&] {
        const Dual<2> crumbled = ruggedness(at, farthest_deviation * metal::max(joint.width.x, joint.width.y), edge.break_raggedness, branch(seed, 1U)) - normal_quantile(1.0F - joint.missing);
        return saturate(crumbled * farthest_deviation) * joint.cavity;
    };
    const Dual<2> hole = joint.missing > 0.0F ? fallen() : Dual<2>();

    const Surface_state seated = held.with<&Surface_state::element, &Surface_state::edge>(unit.key, unit.edge);
    return {seated.with<&Surface_state::stock, &Surface_state::period, &Surface_state::wear>(unit.stock, float2(0.0F), loss.value > 0.0F ? coverage(-loss).value : 0.0F).raised(surface),
        seated.with<&Surface_state::edge>(-unit.edge),
        level + section + smear - hole,
        unit.local,
        unit.half_extent};
}

inline auto material_units::operator()(const Surface_state held) const -> Surface_state {
    const Laid_unit unit = laid(held);
    return unit.filled(unit.state, unit.bed);
}

#endif
