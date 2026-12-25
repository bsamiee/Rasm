#pragma once

#include "../../shading/primitives.h"
#include "../stage.h"
#include "../structure/strands.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_paper_folds = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_mold {
    float laid PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between the laid wires, 0 for a woven mesh") USUAL(0.0008F, 0.002F);
    float chain PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between the chain wires that hold them, 0 for none") USUAL(0.02F, 0.03F);
    float mark PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Depth the wires press into the sheet") USUAL(0.0F, 0.00003F);
    float wire PARAMETER(parameter_unit_meter, 0.00001F, 0.01F, "Width of the groove a wire leaves") USUAL(0.0004F, 0.001F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the laid wires run in");
} material_mold;

typedef struct ROLE(substance, 0.1F) material_paper {
    simd_float4 color COLOR("Color of a thick stack of sheets, linear Rec.709");
    material_strands fibers MEANING("Fibers standing out of the face");
    material_mold mold;
    float thickness PARAMETER(parameter_unit_meter, 0.00001F, 0.01F, "Caliper of the sheet") USUAL(0.00005F, 0.0005F);
    float translucency PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light that passes to the other side, seen against a lamp") USUAL(0.02F, 0.4F);
    float formation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of the pulp between flocs over the mean thickness") USUAL(0.02F, 0.2F);
    float floc PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Size of a floc") USUAL(0.001F, 0.01F);
    float tooth PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Height of the grain the felt leaves") USUAL(0.0F, 0.0001F);
    float felt PARAMETER(parameter_unit_meter, 0.00001F, 0.05F, "Distance between the grains of the felt") USUAL(0.0002F, 0.003F);
    float mottle PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of tone between flocs, recycled pulp high") USUAL(0.0F, 0.2F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the size on the fibers");
    float diffuse_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the diffuse light between the fibers") USUAL(0.2F, 0.8F);
    uint32_t seed MEANING("Draw of the pulp");
    STAGE
} material_paper;

typedef struct material_paper_fold {
    packed_float2 center PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Point the fold runs through");
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction across the fold");
    float rise PARAMETER(parameter_unit_meter, -0.01F, 0.01F, "Height of its ridge, a valley below 0") USUAL(-0.0005F, 0.0005F);
    float width PARAMETER(parameter_unit_meter, 0.00001F, 0.1F, "Distance from the ridge to where the sheet lies flat") USUAL(0.0005F, 0.005F);
} material_paper_fold;

typedef struct ROLE(substance, 0.3F) material_folded {
    material_paper_fold folds[material_paper_folds];
    uint32_t count PARAMETER(parameter_unit_one, 0.0F, material_paper_folds, "Folds in use");
    float pressing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the finer relief a fold presses flat");
    float cracking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light the broken fibers of a ridge scatter over the sound sheet") USUAL(0.0F, 0.3F);
    STAGE
} material_folded;

#ifdef __METAL_VERSION__

#include "../../shading/gradient_noise.h"
#include "../../shading/pigment.h"
#include "../structure/solids.h"
#include "crumpling.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float settled_pulp = 0.5F;

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto ridge(const Dual<2> across, const float width) -> Dual<2> {
    constexpr float steepness = 16.0F / 7.0F;
    const float step = metal::length(across.slope);
    const float wide = metal::max(width, step);
    const float share = width / wide;
    const Dual<2> place = across * (1.0F / wide);
    const Dual<2> inside = max(1.0F - place * place, 0.0F);
    const Dual<2> section = inside * inside * share;
    return {section.value, section.slope, section.curvature, 0.0F, safe_div(steepness * section.value * step * step * (1.0F - share * share * share), width * width)};
}

static inline auto wire_marks(const Surface_location at, const float2 across, const float pitch, const float wire) -> Dual<2> {
    constexpr float filled = 8.0F / 15.0F;
    constexpr float steepness = 128.0F / 105.0F;
    const auto marked = [&] {
        const Dual<2> place = plane_axis(at, across);
        const float step = metal::length(place.slope);
        const float seen = noise_visibility(step / pitch);
        const float width = 0.5F * wire;
        const float unseen = 1.0F - seen;
        const Dual<2> groove = ridge(place - metal::rint(place.value / pitch) * pitch, width) * seen;
        return Dual<2>(groove.value + unseen * filled * wire / pitch,
            groove.slope,
            groove.curvature,
            0.0F,
            groove.slope_variance + (1.0F - seen * seen) * steepness * wire * step * step / (pitch * width * width));
    };
    return pitch > 0.0F ? marked() : Dual<2>(0.0F);
}

inline auto material_paper::operator()(const Surface_state held) const -> Surface_state {
    const float2 heading = bearing(mold.direction);
    const Dual<2> flocs = swelled(held.stock, 0.0F, material_swell{.height = formation, .width = floc}, settled_pulp, branch(seed, 0U));
    const Dual<2> grain = swelled(held.stock, 0.0F, material_swell{.height = tooth, .width = felt}, settled_pulp, branch(seed, 1U));
    const Dual<2> wires = (wire_marks(held.stock, float2(-heading.y, heading.x), mold.laid, mold.wire) + wire_marks(held.stock, heading, mold.chain, mold.wire)) * mold.mark;
    const Strand_sample web = fibers(straight_guide(held.stock, mold.direction));
    const float pulp = metal::max(1.0F + flocs.value - wires.value / thickness, 0.0F);
    const float3 tone = deep_reflectance(absorption_ratio(float3(color.rgb)) * metal::exp(mottle * safe_div(flocs.value, formation)), float3(1.0F));
    const auto sized = roughened(dielectric_surface(tone, roughness), web.spread, held.stock);
    const auto sheet = with<&metal_surface_properties::diffuse_roughness,
        &metal_surface_properties::subsurface,
        &metal_surface_properties::subsurface_radius,
        &metal_surface_properties::thin_wall,
        &metal_surface_properties::thickness>(sized, diffuse_roughness, float4(tone, metal::pow(translucency, pulp)), float4(sized.subsurface_radius.rgb, 1.0F), 1.0F, thickness);
    return held.replaced(sheet, 1.0F, held.constituent).raised(flocs * (0.5F * thickness) + grain - wires + web.height);
}

inline auto material_folded::operator()(const Surface_state held) const -> Surface_state {
    struct Folding {
        Dual<2> rise;
        Dual<2> pressed;
        float broken;
    };

    const Folding found = fold(Steps<material_paper_folds>(count), Folding{0.0F, 0.0F, 0.0F}, [&](const uint index, const Folding before) {
        const material_paper_fold crease = folds[index];
        const float2 normal = bearing(crease.angle);
        const Dual<2> section = ridge(plane_axis(held.stock, normal) - metal::dot(float2(crease.center), normal), crease.width);
        return Folding{before.rise + section * crease.rise, max(before.pressed, section), metal::max(before.broken, section.value * float(crease.rise > 0.0F))};
    });
    return held.with<&Surface_state::surface>(whitened(held.surface, cracking * found.broken)).raised(found.rise - held.height * found.pressed * pressing);
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_strands material_strands_pulp = {
    .length = 0.0012F, .length_spread = 1.0F, .width = 0.00003F, .width_spread = 0.6F, .depth = 0.000006F, .depth_spread = 0.8F, .curvature_spread = 900.0F, .orientation_spread = 3.1416F, .density = 1.5F, .density_spread = 0.6F, .taper = 0.3F
};

PRESET material_mold material_mold_laid = {.laid = 0.0011F, .chain = 0.025F, .mark = 0.00002F, .wire = 0.0008F};

PRESET material_paper material_paper_copy = {
    .color = {0.86F, 0.88F, 0.90F, 1.0F}, .fibers = material_strands_pulp, .thickness = 0.0001F, .translucency = 0.08F, .formation = 0.05F, .floc = 0.003F, .tooth = 0.000004F, .felt = 0.0004F, .roughness = 0.6F, .diffuse_roughness = 0.4F, .mottle = 0.01F
};
PRESET material_paper material_paper_laid = {
    .color = {0.80F, 0.75F, 0.63F, 1.0F}, .fibers = material_strands_pulp, .mold = material_mold_laid, .thickness = 0.00018F, .translucency = 0.12F, .formation = 0.1F, .floc = 0.005F, .tooth = 0.00001F, .felt = 0.0008F, .roughness = 0.7F, .diffuse_roughness = 0.6F, .mottle = 0.05F, .seed = 1U
};
PRESET material_paper material_paper_watercolor = {
    .color = {0.85F, 0.83F, 0.77F, 1.0F}, .fibers = material_strands_pulp, .thickness = 0.0005F, .translucency = 0.02F, .formation = 0.06F, .floc = 0.006F, .tooth = 0.00011F, .felt = 0.0016F, .roughness = 0.8F, .diffuse_roughness = 0.7F, .mottle = 0.02F, .seed = 2U
};
PRESET material_paper material_paper_kraft = {
    .color = {0.38F, 0.24F, 0.13F, 1.0F}, .fibers = material_strands_pulp, .thickness = 0.00012F, .translucency = 0.05F, .formation = 0.18F, .floc = 0.006F, .tooth = 0.000006F, .felt = 0.0005F, .roughness = 0.55F, .diffuse_roughness = 0.5F, .mottle = 0.12F, .seed = 3U
};
PRESET material_paper material_paper_tissue = {
    .color = {0.88F, 0.87F, 0.84F, 1.0F}, .fibers = material_strands_pulp, .thickness = 0.00004F, .translucency = 0.45F, .formation = 0.25F, .floc = 0.004F, .tooth = 0.00001F, .felt = 0.0006F, .roughness = 0.7F, .diffuse_roughness = 0.6F, .mottle = 0.01F, .seed = 4U
};

PRESET material_folded material_folded_letter = {
    .folds = {{.center = {0.0F, 0.099F}, .angle = 1.5708F, .rise = 0.00025F, .width = 0.0012F}, {.center = {0.0F, 0.198F}, .angle = 1.5708F, .rise = -0.00025F, .width = 0.0012F}}, .count = 2U, .pressing = 0.6F, .cracking = 0.08F
};
