#pragma once

#include "../layouts/units.h"
#include "../structure/fractures.h"
#include "log.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_gouging {
    float length PARAMETER(parameter_unit_meter, 0.0001F, 100.0F, "Distance along a cut before the blade meets the next") USUAL(0.02F, 10.0F);
    float width PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance between cuts beside each other") USUAL(0.0008F, 0.05F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Depth of a cut under the ridge it leaves") USUAL(0.0F, 0.002F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Departure of places and depths of the cuts from even ones");
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of a cut from the grain");
    float arc PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Radius a round blade swings its cuts on, 0 for straight ones");
} material_gouging;

typedef struct material_tooling {
    material_gouging blade MEANING("Hollows the blade left, neighbors meeting in a sharp ridge");
    material_gouging feed MEANING("Finer marks of teeth or knives as the board moved past them");
    material_strands scratches MEANING("Scratches of grit or wire along the grain");
    float erosion PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Depth a brush tears out of the softest wood") USUAL(0.0F, 0.001F);
    float fuzz PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness torn fibers add") USUAL(0.0F, 0.4F);
} material_tooling;

typedef struct material_charring {
    simd_float4 color MEANING("Color of charcoal, linear Rec.709, and its roughness");
    material_fractures cracks MEANING("Cracks that open as the skin burns and shrinks");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height burnt from the softest wood") USUAL(0.0002F, 0.003F);
    float degree PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the wood burnt to charcoal, the dense wood burning last");
    float crown PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height a scale of charcoal rises above the cracks around it") USUAL(0.0F, 0.002F);
    float reach PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Distance from a crack over which it rises") USUAL(0.001F, 0.01F);
} material_charring;

typedef struct material_greying {
    simd_float4 color MEANING("Color of cellulose that sun and rain leave behind, and the roughness of its loose fibers");
    simd_float4 mildew MEANING("Color of the mildew in open wood, and the share it takes");
    material_rays checks MEANING("Cracks that open along the rays as the face dries");
    float degree PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the color sun and rain took, soft wood giving it up first");
    float erosion PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Depth washed out of the softest wood, the grain standing up as ridges") USUAL(0.0F, 0.002F);
    float opening PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Depth of a check over its width") USUAL(1.0F, 10.0F);
    float patch PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between places the weather reached more and less") USUAL(0.02F, 1.0F);
    float stretch PARAMETER(parameter_unit_one, 1.0F, 100.0F, "Length of such a place along the fibers over its width") USUAL(2.0F, 10.0F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of the weather between those places, soft wood taking more of it");
} material_greying;

typedef struct material_oiling {
    simd_float4 tint MEANING("Color light keeps on one pass through the oil in wood of half its volume, linear Rec.709");
    float uptake PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the hollow volume the oil fills");
    float deepening PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Extra absorption of hollow wood once oil stops it from scattering") USUAL(0.3F, 1.5F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the skin rubbed oil leaves") USUAL(0.2F, 0.5F);
    float filling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the relief of the pores the oil levels");
} material_oiling;

typedef struct material_timber {
    material_units boards MEANING("Layout of the boards, a module of 0 leaving one face");
    material_sawing sawing;
    material_log wood;
    material_tooling tooling;
    material_charring charring;
    material_greying greying;
    material_oiling oiling;
    simd_float4 joint MEANING("Color of what gathers between the boards, and its roughness");
    STAGE
} material_timber;

// --- [VALUES] --------------------------------------------------------------------------

// --- [CUTS]

PRESET material_sawing material_sawing_plain = {.scatter = {3.0F, 0.03F, 0.08F, 6.2832F}, .distance = 0.10F, .feed = 0.025F, .seed = 3U};
PRESET material_sawing material_sawing_rift = {.scatter = {3.0F, 0.02F, 0.06F, 6.2832F}, .distance = 0.18F, .angle = 0.785F, .feed = 0.025F, .seed = 3U};
PRESET material_sawing material_sawing_quarter = {.scatter = {3.0F, 0.0F, 0.06F, 6.2832F}, .distance = 0.18F, .angle = 1.5708F, .feed = 0.025F, .seed = 3U};
PRESET material_sawing material_sawing_end = {.scatter = {3.0F, 0.04F, 0.08F, 6.2832F}, .distance = 0.08F, .pitch = 1.5708F, .feed = 0.025F, .seed = 3U};
PRESET material_sawing material_sawing_crown_book = {.leaf = {2.6F, 0.32F}, .distance = 0.11F, .feed = 0.0006F, .match = material_match_book, .seed = 3U};
PRESET material_sawing material_sawing_crown_slip = {.leaf = {2.6F, 0.32F}, .distance = 0.11F, .feed = 0.0006F, .match = material_match_slip, .seed = 3U};
PRESET material_sawing material_sawing_crown_random = {.scatter = {3.0F, 0.04F, 0.08F, 6.2832F}, .leaf = {2.6F, 0.2F}, .distance = 0.11F, .match = material_match_random, .seed = 3U};
PRESET material_sawing material_sawing_rotary = {.distance = 0.2F, .arc = 5.0F, .feed = 0.0015F, .seed = 3U};
PRESET material_sawing material_sawing_crotch = {.seed = 3U};
PRESET material_sawing material_sawing_half_round = {.leaf = {2.6F, 0.36F}, .distance = 0.16F, .arc = 3.0F, .feed = 0.0006F, .match = material_match_book, .seed = 3U};

// --- [TOOLS]

PRESET material_tooling material_tooling_planed = {.feed = {.length = 0.4F, .width = 0.0016F, .depth = 0.0000025F, .spread = 0.3F, .angle = 1.5708F}};
PRESET material_tooling material_tooling_sanded = {
    .scratches = {.length = 0.012F, .length_spread = 1.0F, .width = 0.00009F, .width_spread = 0.8F, .depth = -0.000004F, .depth_spread = 0.8F, .orientation_spread = 0.06F, .density = 0.7F, .taper = 0.8F, .displaced = 0.3F, .seed = 21U}, .fuzz = 0.03F};
PRESET material_tooling material_tooling_bandsawn = {.feed = {.length = 3.0F, .width = 0.0022F, .depth = 0.00016F, .spread = 0.9F, .angle = 1.53F}, .erosion = 0.00004F, .fuzz = 0.35F};
PRESET material_tooling material_tooling_circular_sawn = {.feed = {.length = 6.0F, .width = 0.0045F, .depth = 0.00035F, .spread = 0.9F, .angle = 1.5708F, .arc = 0.45F}, .erosion = 0.00005F, .fuzz = 0.35F};
PRESET material_tooling material_tooling_brushed = {
    .scratches = {.length = 0.05F, .length_spread = 1.0F, .width = 0.0003F, .width_spread = 1.0F, .depth = -0.00002F, .depth_spread = 1.0F, .orientation_spread = 0.02F, .density = 0.4F, .taper = 0.8F, .displaced = 0.2F, .seed = 22U}, .erosion = 0.00045F, .fuzz = 0.12F};
PRESET material_tooling material_tooling_scraped = {.blade = {.length = 0.28F, .width = 0.036F, .depth = 0.0007F, .spread = 0.9F}, .erosion = 0.00005F, .fuzz = 0.04F};
PRESET material_tooling material_tooling_carved = {.blade = {.length = 0.052F, .width = 0.024F, .depth = 0.0028F, .spread = 0.7F, .angle = 0.12F}, .fuzz = 0.04F};

// --- [AGES]

PRESET material_charring material_charring_alligator = {.color = {0.012F, 0.0115F, 0.011F, 0.55F},
    .cracks = {.walls = {.amplitude = 0.0012F, .reach = 0.012F, .hurst = 0.8F}, .spacing = {0.075F, 0.09F, 0.0F}, .turn = 0.12F, .spread = 0.7F, .bend = 0.2F, .share = 1.0F, .aperture = 0.0022F, .aperture_spread = 0.4F, .scaling = 0.5F, .zone = 0.3F, .divisions = 6U, .division = 1.0F, .rounding = 0.04F, .curl_reach = 0.01F, .ratio = 0.5F, .taper = 0.5F, .segment = 1.0F, .seed = 31U},
    .depth = 0.0012F, .degree = 1.0F, .crown = 0.0011F, .reach = 0.004F};
PRESET material_charring material_charring_brushed = {.color = {0.014F, 0.013F, 0.0125F, 0.6F}, .cracks = {.spacing = {1.0F, 1.0F, 0.0F}}, .depth = 0.0009F, .degree = 0.82F, .reach = 0.004F};
PRESET material_greying material_greying_silver = {.color = {0.36F, 0.335F, 0.295F, 0.82F}, .mildew = {0.05F, 0.047F, 0.042F, 0.35F},
    .checks = {.pitch = 0.012F, .height = 0.09F, .width = 0.0004F, .spread = 1.3F, .length = 0.3F, .stray = 0.002F, .reach = 0.05F}, .degree = 0.94F, .erosion = 0.0007F, .opening = 5.0F, .patch = 0.18F, .stretch = 4.0F, .unevenness = 0.35F};
PRESET material_greying material_greying_fresh = {.color = {0.42F, 0.36F, 0.28F, 0.7F}, .mildew = {0.06F, 0.05F, 0.04F, 0.08F},
    .checks = {.pitch = 0.03F, .height = 0.05F, .width = 0.0002F, .spread = 1.0F, .length = 0.2F, .stray = 0.002F, .reach = 0.05F}, .degree = 0.4F, .erosion = 0.00018F, .opening = 4.0F, .patch = 0.3F, .stretch = 4.0F, .unevenness = 0.4F};
PRESET material_oiling material_oiling_linseed = {.tint = {0.97F, 0.86F, 0.66F, 1.0F}, .uptake = 0.8F, .deepening = 0.8F, .roughness = 0.36F, .filling = 0.25F};
PRESET material_oiling material_oiling_hardwax = {.tint = {0.99F, 0.94F, 0.83F, 1.0F}, .uptake = 0.55F, .deepening = 0.6F, .roughness = 0.42F, .filling = 0.4F};

// --- [LAYOUTS]

PRESET material_units material_units_plank_floor = {.cell = {.corners = {{0.0F, 0.0F, 0.0F}, {1.0F, 1.0F, 0.0F}}, .sides = {2U}, .repeat = {1.0F, 0.383F, 1.0F}}, .module = {1.8F, 0.16F}, .scatter = {0.1F, 0.0F},
    .tolerance = {.tilt = {0.0F, 0.0003F}, .thickness = 0.00004F, .reach = 1.0F, .span = 10.0F}, .edge = {.width = 0.0014F, .depth = 0.0009F, .fullness = 1.4F, .break_size = 0.002F}, .joint = {.width = {0.0004F, 0.0004F}, .recess = 0.003F, .fullness = 2.0F, .feather = 4.0F}, .turns = 2U, .seed = 41U};
PRESET material_units material_units_herringbone_floor = {.cell = {.corners = {{0.0F, 0.0F, 0.0F}, {5.0F, 1.0F, 0.0F}, {5.0F, 0.0F, 0.0F}, {6.0F, 5.0F, 0.0F}}, .sides = {2U, 2U}, .repeat = {10.0F, -1.0F, 1.0F}}, .module = {0.09F, 0.09F},
    .tolerance = {.tilt = {0.0F, 0.001F}, .thickness = 0.00004F, .reach = 1.0F, .span = 10.0F}, .edge = {.width = 0.0008F, .depth = 0.0004F, .fullness = 1.4F, .break_size = 0.002F}, .joint = {.width = {0.0002F, 0.0002F}, .recess = 0.002F, .fullness = 2.0F, .feather = 4.0F}, .angle = 0.7854F, .turns = 2U, .seed = 42U};
PRESET material_units material_units_weathered_cladding = {.cell = {.corners = {{0.0F, 0.0F, 0.0F}, {1.0F, 1.0F, 0.0F}}, .sides = {2U}, .repeat = {1.0F, 0.383F, 1.0F}}, .module = {2.4F, 0.145F}, .scatter = {0.1F, 0.0F},
    .tolerance = {.size = {0.0F, 0.0012F}, .tilt = {0.0F, 0.012F}, .turn = 0.0008F, .thickness = 0.0008F, .wander = 0.0004F, .reach = 0.12F, .span = 10.0F}, .edge = {.width = 0.003F, .depth = 0.0022F, .fullness = 1.8F, .breakage = 0.1F, .break_size = 0.006F, .break_slope = 0.3F, .break_halvings = 2U}, .joint = {.width = {0.003F, 0.005F}, .recess = 0.012F, .fullness = 2.0F, .feather = 4.0F}, .turns = 2U, .seed = 43U};

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto gouged(const material_gouging cuts, const Surface_location at, const uint field) -> Dual<2> {
    const Strand_guide guide = cuts.arc > 0.0F ? swept_guide(at, cuts.angle, cuts.arc) : straight_guide(at, cuts.angle);
    const Dual<2> along = guide.along / cuts.length;
    const Dual<2> across = guide.across / cuts.width;
    const float2 first = metal::floor(float2(along.value, across.value)) - 1.0F;
    const float seen = noise_visibility(metal::length(across.slope));
    const Dual<2> lowest = fold(0U, 9U, 1U, Dual<2>(INFINITY), [&](const uint index, const Dual<2> held) {
        const float2 cell = first + float2(index % 3U, index / 3U);
        const float4 draw = cuts.spread * (unit_draws(int4(int2(cell), 0, 0), field) - 0.5F);
        const Dual<2> u = along - (cell.x + 0.5F + draw.x);
        const Dual<2> v = across - (cell.y + 0.5F + draw.y);
        return min(held, (u * u + v * v) * 4.0F + draw.z);
    });
    const float lost = (1.0F - seen * seen) * (64.0F / 12.0F) * cuts.depth * cuts.depth / (cuts.width * cuts.width);
    return lowest * (cuts.depth * seen) + Dual<2>(0.0F, float2(0.0F), metal::float2x2(0.0F), 0.0F, lost);
}

static inline auto resurfaced(const Grown wood, const Surface_state state) -> Grown {
    return {state, wood.section, wood.density, wood.pore, wood.solid};
}

static inline auto recolored(const Grown wood, const float3 absorbed, const float roughness) -> Grown {
    auto surface = wood.state.surface;
    surface.base = float4(metal::exp(-absorbed), 1.0F);
    surface.roughness = metal::saturate(roughness);
    return resurfaced(wood, wood.state.with<&Surface_state::surface>(surface));
}

static inline auto lowered(const Grown wood, const Dual<2> loss) -> Grown { return resurfaced(wood, wood.state.raised(-loss)); }

static inline auto worked(const material_tooling tool, const Grown wood, const Surface_location face) -> Grown {
    const auto scratched = [&] {
        const Strand_sample marks = tool.scratches(straight_guide(face, 0.0F));
        return resurfaced(wood, wood.state.with<&Surface_state::surface>(roughened(wood.state.surface, marks.spread, face)).raised(marks.height));
    };
    const Grown marked = tool.scratches.density > 0.0F ? scratched() : wood;
    const auto held = marked.state.surface;
    return lowered(recolored(marked, absorbance(held.base.rgb), metal::mix(held.roughness, 1.0F, tool.fuzz)), wood.softness() * tool.erosion);
}

static inline auto charred(const material_charring burn, const Grown wood, const Surface_location face) -> Grown {
    struct Crust {
        Dual<2> open;
        Dual<2> fall;
    };

    const auto cracked = [&]() -> Crust {
        const Fractured crack = fractures(burn.cracks, {face.point.yxz, face.dx.yxz, face.dy.yxz});
        const Dual<2> open = crack.filled(0.0F);
        return {open, exp(-max(crack.edge, 0.0F) / burn.reach) * burn.crown + open * crack.opening};
    };
    const Crust crust = burn.cracks.aperture > 0.0F ? cracked() : Crust{};
    const Dual<2> soft = wood.softness();
    const auto held = wood.state.surface;
    const float burnt = metal::max(metal::saturate(2.0F * burn.degree - 1.0F + soft.value), burn.degree * crust.open.value);
    const float3 scorched = absorbance(held.base.rgb) * (1.0F + burn.degree);
    return lowered(recolored(wood, metal::mix(scorched, absorbance(burn.color.rgb), burnt), fourth_mean(held.roughness, burn.color.a, burnt)), (soft * burn.depth + crust.fall) * burn.degree);
}

static inline auto greyed(const material_greying weather, const Grown wood, const uint field) -> Grown {
    const Section at = wood.section;
    const Dual<2> soft = wood.softness();
    const float cloud = weather.unevenness * standard_noise(float3(at.along.value / weather.stretch, at.across.value, at.through.value) / weather.patch, branch(field, 1U));
    const float reached = metal::saturate(weather.degree * (1.0F + cloud + weather.unevenness * (soft.value - 0.5F)));
    const Opening check = rays_cut(weather.checks, at, at.pixel(), branch(field, 2U));
    const float mildewed = metal::saturate(weather.mildew.a * (2.0F * soft.value + cloud) + wood.pore.share + check.share);
    const float3 silver = metal::mix(absorbance(weather.color.rgb), absorbance(weather.mildew.rgb), mildewed);
    const auto held = wood.state.surface;
    return lowered(recolored(wood, metal::mix(absorbance(held.base.rgb), silver, metal::max(reached, metal::saturate(check.share))), fourth_mean(held.roughness, weather.color.a, reached)), soft * (weather.erosion * reached) + check.depth * weather.opening);
}

static inline auto oiled(const material_oiling oil, const Grown wood) -> Grown {
    const float soaked = oil.uptake * (1.0F - wood.solid);
    const float skinned = oil.uptake * (1.0F - wood.pore.share);
    const auto held = wood.state.surface;
    const float3 absorbed = absorbance(held.base.rgb) * (1.0F + oil.deepening * soaked * (1.0F + wood.pore.share)) + 2.0F * soaked * absorbance(oil.tint.rgb);
    return lowered(recolored(wood, absorbed, fourth_mean(held.roughness, oil.roughness, skinned)), -(wood.pore.depth * (oil.filling * oil.uptake)));
}

inline auto material_timber::operator()(const Surface_state held) const -> Surface_state {
    const bool laid_out = boards.module.x > 0.0F;
    const Laid_unit laid = laid_out ? boards.laid(held) : Laid_unit{held, held, -INFINITY, held.stock.point.xy, float2(INFINITY)};
    const Surface_location face{float3(laid.local, laid.state.stock.point.z), laid.state.stock.dx, laid.state.stock.dy};
    const uint key = laid.state.element;
    const auto cut = [&](const material_gouging marks, const uint lane) { return marks.depth > 0.0F ? gouged(marks, face, branch(key, lane)) : Dual<2>(0.0F); };
    const Dual<2> shape = cut(tooling.blade, 1U) + cut(tooling.feed, 2U);
    const Dual<2> eased = laid_out && laid.state.edge.value < 0.0F ? laid.state.height - held.height : Dual<2>(0.0F);
    const Dual<2> level = shape + eased;
    const Surface_location exposed{face.point + float3(0.0F, 0.0F, level.value), face.dx + float3(0.0F, 0.0F, level.slope.x), face.dy + float3(0.0F, 0.0F, level.slope.y)};

    const Surface_state board = laid.state.with<&Surface_state::stock>(exposed).raised(shape);
    const Grown planed = worked(tooling, wood.grown(sawing(board)), face);
    const Grown burnt = charring.degree > 0.0F ? charred(charring, planed, face) : planed;
    const Grown weathered = greying.degree > 0.0F ? greyed(greying, burnt, branch(key, 3U)) : burnt;
    const Surface_state finished = (oiling.uptake > 0.0F ? oiled(oiling, weathered) : weathered).state;

    const auto joined = [&] {
        auto dirt = held.surface;
        dirt.base = float4(joint.rgb, 1.0F);
        dirt.roughness = joint.a;
        return laid.filled(finished, laid.bed.with<&Surface_state::surface, &Surface_state::constituent>(dirt, material_wood_joint));
    };
    return laid_out ? joined() : finished;
}

#endif
