#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "crumpling.h"
#include "graphics/materials/structure/solids.h"
#include "graphics/shading/fields/gradient_noise.h"
#include "graphics/shading/color/pigment.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_paper_folds = 8 };

#ifdef __METAL_VERSION__
constexpr constant float pulp_hurst_exponent = 0.5F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_mold {
    float laid PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between the laid wires, 0 for no laid wires") USUAL(0.0008F, 0.002F);
    float chain PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between the chain wires that hold them, 0 for none") USUAL(0.02F, 0.03F);
    float mesh PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Pitch of a woven forming mesh, 0 for no mesh") USUAL(0.0001F, 0.001F);
    float mark PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Depth the wires press into the sheet") USUAL(0.0F, 0.00003F);
    float wire PARAMETER(parameter_unit_meter, 0.00001F, 0.01F, "Width of the groove a wire leaves") USUAL(0.0004F, 0.001F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the laid wires run in");
} material_mold;

typedef struct ROLE(substance, 0.1F) material_paper {
    simd_float4 color COLOR("Color of a thick stack of sheets in linear Rec.709, with alpha giving sheet coverage");
    material_strands fibers MEANING("Pulp strands of the furnish, including their dimensions and alignment");
    material_mold mold;
    float thickness PARAMETER(parameter_unit_meter, 0.00001F, 0.01F, "Caliper of the sheet") USUAL(0.00005F, 0.0005F);
    float translucency PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light that passes to the other side, seen against a lamp") USUAL(0.02F, 0.4F);
    float formation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of the pulp between flocs over the mean thickness") USUAL(0.02F, 0.2F);
    float floc PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Size of a floc") USUAL(0.001F, 0.01F);
    float tooth PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Height of the grain the felt leaves") USUAL(0.0F, 0.0001F);
    float felt PARAMETER(parameter_unit_meter, 0.00001F, 0.05F, "Distance between the grains of the felt") USUAL(0.0002F, 0.003F);
    float mottle PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of tone between flocs, recycled pulp high") USUAL(0.0F, 0.2F);
    float fiber_contrast PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Difference in fiber absorption from the furnish as a whole");
    float calendering PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the surface relief and slope pressed out between finishing rolls");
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
    float length PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length of the crease including its taper, 0 if it crosses the whole sheet");
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Spread of the crease from its nominal line") USUAL(0.0F, 0.0003F);
} material_paper_fold;

typedef struct ROLE(substance, 0.3F) material_folded {
    material_paper_fold folds[material_paper_folds];
    uint32_t count PARAMETER(parameter_unit_one, 0.0F, material_paper_folds, "Folds in use");
    float pressing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the finer relief a fold presses flat");
    float cracking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light the broken fibers of a ridge scatter over the sound sheet") USUAL(0.0F, 0.3F);
    float rupture PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheet opened by rupture where creases meet");
    uint32_t seed MEANING("Draw of the crease strain");
    STAGE
} material_folded;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SHEET_FORMATION]

static inline auto mold_marks(const material_mold mold, const Surface_location at) -> Dual<2> {
    const Strand_guide axes = straight_guide(at, mold.direction);
    const auto engraved = [&](const Dual<2> position, const float pitch) { return pitch > 0.0F ? Crease_profile{0.5F * mold.wire, pitch}(position) : Dual<2>(); };
    const auto imprinted = [&] {
        const float2 pitch = mold.mesh > 0.0F ? float2(mold.mesh) : float2(mold.laid, mold.chain);
        const Dual<2> first = engraved(axes.across, pitch.x);
        const Dual<2> second = engraved(axes.along, pitch.y);
        return first + second - first * second;
    };
    return mold.mark > 0.0F ? mold.mark * imprinted() : Dual<2>();
}

static inline auto transmitted_pulp(const float passing, const Dual<2> mass) -> float {
    const float extinction = -metal::log(metal::max(passing, FLT_MIN));
    const float density = metal::max(mass.value, 0.0F);
    const float deviation = metal::sqrt(metal::max(mass.variance, 0.0F));
    return passing > 0.0F ? 0.5F * (metal::exp(-extinction * metal::max(density - deviation, 0.0F)) + metal::exp(-extinction * (density + deviation))) : 0.0F;
}

inline auto material_paper::operator()(const Surface_state held) const -> Surface_state {
    const Dual<2> flocs = swelled(held.stock, 0.0F, material_swell{.height = formation, .width = floc}, pulp_hurst_exponent, branch(seed, 0U));
    const Dual<2> grain = swelled(held.stock, 0.0F, material_swell{.height = tooth, .width = felt}, pulp_hurst_exponent, branch(seed, 1U));
    const Dual<2> wires = mold_marks(mold, held.stock);
    const material_strands furnish = with<&material_strands::seed>(fibers, branch(fibers.seed, seed));
    const Strand_sample web = furnish(straight_guide(held.stock, mold.direction));
    const float retained = 1.0F - calendering;
    const Dual<2> mass = max(1.0F + flocs + (web.height - wires) * (1.0F / thickness), 0.0F);
    const float fiber = web.coverage() - shading::removed_share(fibers.density);
    const float absorption = metal::exp(mottle * safe_div(flocs.value, formation) + fiber_contrast * fiber);
    const float3 tone = deep_reflectance(absorption_ratio(float3(color.rgb)) * absorption, float3(1.0F));
    const auto sized = roughened(dielectric_surface(tone, roughness * metal::sqrt(retained)), web.spread * (retained * retained), held.stock);
    const auto sheet = with<&metal_surface_properties::diffuse_roughness,
        &metal_surface_properties::subsurface,
        &metal_surface_properties::subsurface_radius,
        &metal_surface_properties::thin_wall,
        &metal_surface_properties::thickness,
        &metal_surface_properties::opacity>(
        sized, diffuse_roughness * retained, float4(tone, transmitted_pulp(translucency, mass)), float4(float3(thickness), 1.0F), 1.0F, thickness * mass.value, color.w);
    return held.replaced(sheet, 1.0F, held.constituent)
        .with<&Surface_state::element>(web.coverage() > 0.5F ? web.element : held.element)
        .raised(retained * (flocs * (0.5F * thickness) + grain - wires + web.height));
}

// --- [FOLDING]

inline auto material_folded::operator()(const Surface_state held) const -> Surface_state {
    struct Folding {
        Dual<2> rise;
        Dual<2> pressed;
        float broken;
        metal::float2x2 strain = metal::float2x2(0.0F);
    };

    const Folding found = fold(Steps<material_paper_folds>(count), Folding{}, [&](const uint index, const Folding before) {
        const material_paper_fold crease = folds[index];
        const float2 normal = bearing(crease.angle);
        const float2 tangent(-normal.y, normal.x);
        const Dual<2> along = plane_axis(held.stock, tangent) - metal::dot(float2(crease.center), tangent);
        const Dual<2> across = plane_axis(held.stock, normal) - metal::dot(float2(crease.center), normal);
        const auto drift = [&] {
            const float reach = metal::max(crease.length, 16.0F * crease.width);
            const Dual<2> draw = gradient_noise(branch(seed, index))(float2(along.value / reach, 0.5F), metal::length(along.slope) / reach);
            return along.mapped(draw.value, draw.slope.x / reach, draw.curvature[0].x / (reach * reach)) * (crease.wander / noise_deviation);
        };
        const Dual<2> end = crease.length > 0.0F ? Crease_profile{0.5F * crease.length}(along) : Dual<2>(1.0F);
        const Dual<2> section = end * Crease_profile{crease.width}(across + (crease.wander > 0.0F ? drift() : Dual<2>()));
        const float broken = section.value * metal::saturate(safe_div(metal::abs(crease.rise), crease.width));
        return Folding{before.rise + section * crease.rise, max(before.pressed, section), metal::max(before.broken, broken), before.strain + Dual<2>::outer(normal, normal * broken)};
    });
    const float crossing = metal::saturate(metal::determinant(found.strain));
    const float strained = metal::saturate(found.broken + crossing);
    const float caliper = 0.5F * held.surface.thickness;
    const Dual<2> pressed = caliper > 0.0F ? max(min(held.height, caliper), -caliper) : held.height;
    return held.with<&Surface_state::surface, &Surface_state::wear>(shade_crease(held.surface, cracking * strained, rupture * crossing), metal::max(held.wear, strained))
        .raised(found.rise - pressed * found.pressed * pressing);
}

#endif
