#pragma once

#include "../aggregates/matrix.h"
#include "../coatings/strokes.h"
#include "../stage.h"
#include "../structure/strands.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 1.0F) material_plaster_coat {
    material_matrix mix MEANING("Binder with its sand and pits, its grit the lumps a thrown coat stands in");
    material_strokes tool MEANING("Passes that spread the mix, marking it wherever their plane touches");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Mean thickness, a coat showing what lies under it wherever its relief dips lower, 0 for no coat") USUAL(0.0003F, 0.012F);
    float struck PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Depth below the highest lump of the plane the tool passes at, 0 for a coat left as thrown") USUAL(0.0F, 0.012F);
    float tear PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Distance passes and their marks stray from their line as the mix tears") USUAL(0.0F, 0.004F);
    float hiding PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness of the mix that lets a third of what lies under it through, 0 for an opaque mix") USUAL(0.0F, 0.0006F);
    float burnish PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the roughness and the open pores a pass of mean load closes where it touches");
#ifdef __METAL_VERSION__
    auto over(const Surface_state ground, const Dual<2> datum) const -> Surface_state;
#endif
    STAGE
} material_plaster_coat;

typedef struct ROLE(substance, 1.0F) material_plaster {
    material_plaster_coat undercoat;
    material_plaster_coat top;
    STAGE
} material_plaster;

// --- [PRESETS] -------------------------------------------------------------------------

#define MIX(red, green, blue, open, draw, ...) {.color = {red, green, blue}, .porosity = open, __VA_ARGS__, .marbling = 0.7F, .roughness = 0.86F, .seed = draw}
#define SANDED(red, green, blue, open, draw, grain, area, rise, ...) MIX(red, green, blue, open, draw, .sand = {.color = {1.35F * (red), 1.35F * (green), 1.35F * (blue)}, .dark = {0.5F * (red), 0.5F * (green), 0.55F * (blue)}, .opacity = 0.4F, .size = grain, .share = area, .relief = rise, .raggedness = 0.2F, .roughness = 0.85F, .halvings = 2U, .seed = 9U + (draw)}, __VA_ARGS__)
#define LUMPS(grain, area, rise, count) {.size = grain, .share = area, .relief = rise, .raggedness = 0.3F, .running = 0.4F, .fall = 1.5708F, .halvings = count, .seed = 7U}
#define PASSES(side, draw, ...) {.pass = {side, 0.5F * (side)}, .overlap = 0.3F, __VA_ARGS__, .seed = draw}
#define FLOATED(red, green, blue) {.mix = SANDED(red, green, blue, 0.28F, 21U, 0.0015F, 0.6F, 0.5F, .relief = 0.0003F, .pitch = 0.06F, .persistence = 0.6F, .mottle = 0.06F, .patch = 0.2F), .tool = PASSES(0.18F, 22U, .swing = 3.1416F, .bow = 8.0F, .feather = 0.03F, .load = 0.05F, .marks = material_strands_floated_sand), .thickness = 0.008F, .struck = 0.0012F, .burnish = 0.05F}
#define BURNISHED(red, green, blue, draw, film, veil) {.mix = MIX(red, green, blue, 0.25F, draw, .relief = 0.00004F, .pitch = 0.1F, .persistence = 0.5F, .mottle = 0.04F, .patch = 0.08F), .tool = PASSES(0.16F, draw, .swing = 3.1416F, .bow = 6.0F, .feather = 0.004F, .bead = 0.00001F, .load = 0.3F, .marks = material_strands_burnisher), .thickness = film, .struck = 0.0003F, .hiding = veil, .burnish = 0.7F}

// --- [MARKS]

PRESET material_strands material_strands_floated_sand = {.length = 0.03F, .length_spread = 1.2F, .width = 0.0018F, .width_spread = 1.0F, .depth = -0.0004F, .depth_spread = 1.0F, .curvature_spread = 20.0F, .orientation_spread = 0.4F, .density = 0.5F, .density_spread = 1.0F, .taper = 0.8F, .displaced = 0.4F, .seed = 4U};
PRESET material_strands material_strands_burnisher = {.length = 0.06F, .length_spread = 1.5F, .width = 0.0006F, .width_spread = 1.0F, .depth = -0.00001F, .depth_spread = 1.0F, .orientation_spread = 0.1F, .density = 0.15F, .density_spread = 1.0F, .taper = 0.9F, .displaced = 0.3F, .seed = 6U};

// --- [COATS]

PRESET material_plaster_coat material_plaster_coat_floated = FLOATED(0.42F, 0.37F, 0.3F);
PRESET material_plaster_coat material_plaster_coat_skimmed = {
    .mix = MIX(0.47F, 0.464F, 0.442F, 0.3F, 31U, .grit = {.color = {0.2F, 0.19F, 0.17F}, .dark = {0.1F, 0.095F, 0.085F}, .opacity = 0.7F, .size = 0.003F, .share = 0.004F, .relief = -0.5F, .raggedness = 0.25F, .roughness = 0.9F, .halvings = 1U, .seed = 32U}, .relief = 0.00025F, .pitch = 0.3F, .persistence = 0.6F, .mottle = 0.03F, .patch = 0.25F),
    .tool = PASSES(0.45F, 33U, .swing = 3.1416F, .bow = 4.0F, .feather = 0.02F, .bead = 0.00015F, .load = 0.15F, .marks = material_strands_trowel_edge), .thickness = 0.002F, .struck = 0.0012F, .burnish = 0.35F};

// --- [PLASTERS]

PRESET material_plaster material_plaster_gypsum_skim = {.undercoat = material_plaster_coat_skimmed};
PRESET material_plaster material_plaster_sand_float = {.undercoat = material_plaster_coat_floated};
PRESET material_plaster material_plaster_skip_trowel = {.undercoat = FLOATED(0.46F, 0.41F, 0.34F),
    .top = {.mix = SANDED(0.48F, 0.43F, 0.355F, 0.25F, 41U, 0.0006F, 0.5F, 0.35F, .relief = 0.0009F, .pitch = 0.3F, .persistence = 0.55F, .mottle = 0.03F, .patch = 0.3F),
        .tool = PASSES(0.34F, 42U, .missed = 0.18F, .swing = 3.1416F, .bow = 4.0F, .feather = 0.014F, .bead = 0.0018F, .load = 0.45F, .marks = material_strands_trowel_edge, .stipple = {0.004F, 0.0025F}, .relief = 0.00008F), .thickness = 0.004F, .struck = 0.0044F, .tear = 0.004F, .burnish = 0.1F}};
PRESET material_plaster material_plaster_knockdown = {.undercoat = material_plaster_coat_skimmed,
    .top = {.mix = MIX(0.47F, 0.464F, 0.442F, 0.3F, 51U, .grit = LUMPS(0.012F, 0.35F, 0.35F, 1U), .relief = 0.0016F, .pitch = 0.045F, .persistence = 0.5F, .mottle = 0.03F, .patch = 0.25F),
        .tool = PASSES(0.45F, 52U, .swing = 0.3F, .feather = 0.02F, .marks = material_strands_trowel_edge), .thickness = 0.0003F, .struck = 0.0067F, .burnish = 0.25F}};
PRESET material_plaster material_plaster_dragged_stucco = {.undercoat = material_plaster_coat_floated,
    .top = {.mix = SANDED(0.514F, 0.454F, 0.367F, 0.28F, 61U, 0.002F, 0.5F, 0.4F, .relief = 0.0005F, .pitch = 0.02F, .persistence = 0.6F, .mottle = 0.05F, .patch = 0.2F),
        .tool = PASSES(1.2F, 62U, .direction = 1.5708F, .swing = 0.06F, .feather = 0.03F, .load = 0.1F, .marks = material_strands_dragged_stones), .thickness = 0.0035F, .struck = 0.002F, .tear = 0.003F}};
PRESET material_plaster material_plaster_rough_cast = {.undercoat = material_plaster_coat_floated,
    .top = {.mix = SANDED(0.464F, 0.438F, 0.417F, 0.3F, 71U, 0.003F, 0.6F, 0.4F, .grit = LUMPS(0.015F, 0.85F, 0.34F, 2U), .relief = 0.0006F, .pitch = 0.15F, .persistence = 0.7F, .mottle = 0.12F, .patch = 0.02F), .thickness = 0.004F}};
PRESET material_plaster material_plaster_stucco_coarse = {.undercoat = FLOATED(0.415F, 0.392F, 0.364F),
    .top = {.mix = MIX(0.428F, 0.405F, 0.377F, 0.25F, 81U, .grit = LUMPS(0.03F, 0.8F, 0.42F, 2U), .relief = 0.0014F, .pitch = 0.4F, .persistence = 0.65F, .mottle = 0.02F, .patch = 0.3F),
        .tool = PASSES(0.4F, 82U, .direction = 0.5F, .swing = 0.5F, .bow = 1.0F, .feather = 0.02F), .thickness = 0.004F, .struck = 0.0102F, .burnish = 0.15F}};
PRESET material_plaster material_plaster_stucco_fine = {.undercoat = FLOATED(0.415F, 0.396F, 0.375F),
    .top = {.mix = MIX(0.425F, 0.407F, 0.386F, 0.25F, 91U, .grit = LUMPS(0.014F, 0.7F, 0.42F, 1U), .relief = 0.0006F, .pitch = 0.16F, .persistence = 0.65F, .mottle = 0.02F, .patch = 0.3F),
        .tool = PASSES(0.4F, 92U, .direction = 0.5F, .swing = 0.5F, .bow = 1.0F, .feather = 0.02F), .thickness = 0.0002F, .struck = 0.0042F, .burnish = 0.15F}};
PRESET material_plaster material_plaster_venetian = {.undercoat = BURNISHED(0.47F, 0.42F, 0.34F, 101U, 0.001F, 0.0F), .top = BURNISHED(0.66F, 0.62F, 0.54F, 111U, 0.0004F, 0.0003F)};
PRESET material_plaster material_plaster_tadelakt = {
    .undercoat = {.mix = SANDED(0.339F, 0.262F, 0.188F, 0.25F, 121U, 0.0008F, 0.12F, 0.0F, .relief = 0.0004F, .pitch = 0.05F, .persistence = 0.5F, .mottle = 0.12F, .patch = 0.08F),
        .tool = PASSES(0.14F, 122U, .swing = 3.1416F, .bow = 5.0F, .feather = 0.03F, .load = 0.08F, .marks = material_strands_burnisher), .thickness = 0.006F, .struck = 0.002F, .burnish = 0.75F}};

#undef MIX
#undef SANDED
#undef LUMPS
#undef PASSES
#undef FLOATED
#undef BURNISHED

#ifdef __METAL_VERSION__

#include "../aggregates/packing.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto highest(const material_matrix mix) -> float {
    const auto crown = [](const material_spots lumps) { return metal::max(lumps.relief, 0.0F) * lumps.size * (1.0F - 0.5F * metal::exp2(-float(lumps.halvings))); };
    return crown(mix.sand) + crown(mix.grit) + farthest_deviation * mix.relief * (1.0F - mix.skin);
}

static inline auto strayed(const Surface_location at, const Dual<2> x, const Dual<2> y) -> Surface_location {
    return {at.point + float3(x.value, y.value, 0.0F), at.dx + float3(x.slope.x, y.slope.x, 0.0F), at.dy + float3(x.slope.y, y.slope.y, 0.0F)};
}

inline auto material_plaster_coat::over(const Surface_state ground, const Dual<2> datum) const -> Surface_state {
    const auto laid = [&] {
        const Surface_state thrown = mix(ground.with<&Surface_state::height, &Surface_state::coat>(Dual<2>(), Dual<2>()));
        const auto torn = [&] {
            const Unit_fields stray = unit_fields(ground.site, mix.pitch, brownian, branch(mix.seed, 3U));
            return strayed(ground.site, stray[0] * tear, stray[1] * tear);
        };
        const Stroked hand = tool.laid(tear > 0.0F ? torn() : ground.site, 0.0F);
        const float level = struck > 0.0F ? highest(mix) - struck : INFINITY;
        const Dual<2> plane = hand.rise + level;
        const float touched = coverage(plane - thrown.height).value;
        const Dual<2> face = datum + hand.load * thickness + min(thrown.height, plane) - metal::min(level, 0.0F);
        const auto filled = [&](const Dual<2> under) { return max(under, face) * hand.cover + under * (1.0F - hand.cover); };
        const Dual<2> top = filled(ground.coat);
        const float veiled = 1.0F - metal::exp(-safe_div(top.value - ground.coat.value, hiding, INFINITY));
        const float share = coverage(ground.coat - face).value * hand.cover.value * veiled;
        const float closed = metal::saturate(burnish * touched * hand.load.value);
        const auto surface = retoned(roughened(thrown.surface, hand.spread * touched, ground.site), 1.0F - thrown.pores * closed, closed);
        return ground.replaced(surface, share, ground.constituent + 1U)
            .with<&Surface_state::height, &Surface_state::coat, &Surface_state::pores>(filled(ground.height), top, metal::mix(ground.pores, thrown.pores * (1.0F - closed), share));
    };
    return thickness > 0.0F ? laid() : ground;
}

inline auto material_plaster_coat::operator()(const Surface_state held) const -> Surface_state { return over(held, held.coat); }

inline auto material_plaster::operator()(const Surface_state held) const -> Surface_state { return top.over(undercoat(held), held.coat + undercoat.thickness); }

#endif
