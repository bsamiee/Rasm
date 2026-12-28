#pragma once

#include "graphics/materials/cement/terrazzo.h" // IWYU pragma: keep
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/layup.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/fields/rows.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "log.h"
#include "sawing.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SUBSTANCES]

typedef struct material_lathe_checks {
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance from one crack to the next across the grain, 0 for a sheet without") USUAL(0.0005F, 0.005F);
    float depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mean share of a thick sheet they run through from the face that lay on the knife") USUAL(0.3F, 0.9F);
    float thinnest PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness of a sheet that bends off the log without a crack, one little over it cracking less deep") USUAL(0.0005F, 0.001F);
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Width they open to at that face") USUAL(0.00002F, 0.0003F);
    float lean PARAMETER(parameter_unit_radian, -1.4F, 1.4F, "Angle they lean at from square to it") USUAL(0.2F, 0.9F);
    float run PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Length of one along the grain") USUAL(0.01F, 0.2F);
    float outward PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheets laid with that face up");
#ifdef __METAL_VERSION__
    auto opened(const Surface_location sheet, const float thickness, const uint key) const -> Lumen_sample;
#endif
} material_lathe_checks;

typedef struct material_flaking {
    material_strands chips MEANING("Flakes pressed over one another, their length along the turn of their ply");
    float slicing PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Farthest a flake's face turns from the bark toward the rays");
    float distance PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Mean distance from the pith, far beside a flake's width where its years lie flat") USUAL(1.0F, 100.0F);
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of absorption between flakes") USUAL(0.1F, 0.5F);
    float raising PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Height damp adds to a flake, over the height it stands dry") USUAL(0.0F, 10.0F);
} material_flaking;

typedef struct material_pressed_fibers {
    material_constituent body MEANING("Fibers and binder, as a sanded face shows them");
    float face_density PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Density at both faces over that of water") USUAL(0.8F, 1.2F);
    float core_density PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Density in the middle over that of water") USUAL(0.5F, 1.0F);
    float skin PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth over which the one falls toward the other, to 1/e") USUAL(0.0005F, 0.004F);
    float bundle PARAMETER(parameter_unit_meter, 0.0001F, 0.05F, "Width of the widest bundle of fibers") USUAL(0.0003F, 0.003F);
    float flatness PARAMETER(parameter_unit_one, 1.0F, 100.0F, "Width of a bundle over its height, as the press laid them flat") USUAL(1.0F, 8.0F);
    float hurst PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Hurst exponent of the contrast between bundles, 1 where it drifts smoothly, 0.4 for a ragged one and 4 for bundles of one size alone") USUAL(0.3F, 1.0F);
    float contrast PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of density between bundles") USUAL(0.02F, 0.3F);
    float fuzz PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height cut fibers stand up where the body is loosest") USUAL(0.0F, 0.0002F);
} material_pressed_fibers;

typedef struct material_panel_substance {
    material_log wood MEANING("Tree its sheets were cut from, or its flakes");
    material_sawing veneer MEANING("How a sheet, a strip or a lamella was peeled, sliced or sawn from it");
    material_lathe_checks checks MEANING("Cracks the knife opened in a sheet as it bent it off the log");
    material_flaking flakes MEANING("How a mat of that wood was cut and strewn");
    material_pressed_fibers fibers MEANING("What a core is pressed from");
#ifdef __METAL_VERSION__
    auto sheeted(const Laid_ply ply, const Surface_state start) const -> Surface_state;
    auto flaked(const Laid_ply ply, const Laid_ply under, const Surface_state start, const Surface_state binder, const Dual<2> wet) const -> Surface_state;
    auto pressed(const Laid_ply ply, const Surface_state start) const -> Surface_state;
#endif
} material_panel_substance;

ROWS(material_panel_substance);

// --- [WORK_AND_DAMP]

typedef struct material_panel_sanding {
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Mean depth the sander took off the face") USUAL(0.0F, 0.001F);
    material_roughness unevenness MEANING("Rise and fall of the face before, whose high places lose the first sheet");
    float edge PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Further depth it took at the edge, where it tips over") USUAL(0.0F, 0.001F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from the edge over which that falls to 1/e") USUAL(0.005F, 0.05F);
#ifdef __METAL_VERSION__
    auto taken(const Surface_location face, const Dual<2> inward, const uint key) const -> struct Sanded_face;
#endif
} material_panel_sanding;

typedef struct material_panel_damp {
    float reach PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance from a cut edge over which the damp it drank falls to 1/e, 0 for an edge that stayed dry") USUAL(0.005F, 0.05F);
    material_patches places MEANING("Places damp came through the face, as under a leak");
    float swelling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Thickness a soaked panel gains, over that of the dry one") USUAL(0.0F, 0.35F);
    float parting PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Standard deviations by which a soaked bond lets go sooner than a dry one") USUAL(0.0F, 4.0F);
    float blister PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Height the face sheet rises over a place its bond let go") USUAL(0.0F, 0.003F);
#ifdef __METAL_VERSION__
    auto soaked(const Surface_location face, const Dual<2> inward) const -> Dual<2>;
#endif
} material_panel_damp;

typedef struct ROLE(substance, 0.5F) material_panel {
    material_panel_substance_rows substances MEANING("What its plies are made of, each ply naming one");
    material_layup layup MEANING("Its plies from the face through to the back");
    material_layup band MEANING("Strips glued over its edge, from outside inward, their grain along the edge");
    material_panel_sanding sanding;
    material_panel_damp damp;
    STAGE
} material_panel;

#ifdef __METAL_VERSION__

struct Sanded_face {
    Dual<2> cut MEANING("Meters taken off");
    Dual<2> level MEANING("Height of the face that is left");
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SHEETS]

inline auto material_lathe_checks::opened(const Surface_location sheet, const float thickness, const uint key) const -> Lumen_sample {
    constexpr float deepest = 8.0F;
    const float usual = depth * (thickness - thinnest);
    const auto place = sheet.coordinates();
    const bool up = unit_draws(key, 7U).x < outward;
    const Dual<2> from = up ? -place[2] : place[2] + thickness;
    const Dual<2> across = place[1] + from * metal::tan(lean);
    const float column = metal::floor(across.value / spacing);
    const Dual<2> along = place[0] / run + unit_draws(int2(int(column), 0), key).x;
    const float row = metal::floor(along.value);
    const float4 draw = unit_draws(int2(int(column), 1 + int(row)), key);
    const Dual<2> reach = (1.0F - squared(2.0F * (along - row) - 1.0F)) * (usual * (0.5F + draw.x));
    const auto parted = [&] {
        const Dual<2> gape = (1.0F - from / reach) * width;
        return outline_coverage(across - (column + 0.25F + 0.5F * draw.y) * spacing, gape);
    };
    const Dual<2> near = reach.value > metal::max(from.value, 0.0F) ? parted() : Dual<2>();
    const Dual<2> mean = max(1.0F - from / usual, 0.0F) * (width / (3.0F * spacing));
    const Dual<2> share = mix(mean, near, frequency_clamp(length(gradient(across.without_unresolved_variance())) / spacing));
    return {share, share * min(max(reach - from, 0.0F), deepest * width)};
}

[[gnu::always_inline]] inline auto material_panel_substance::sheeted(const Laid_ply ply, const Surface_state start) const -> Surface_state {
    const Wood_sample sheet = wood.grown(start, veneer.cut(start));
    const auto checked = [&] {
        const Lumen_sample crack = checks.opened(start.stock, ply.ply.thickness, start.element);
        const float mouth = lumen_mouth(1.0F - metal::abs(start.stock.normal().z), 1.0F);
        const auto face = sheet.state.surface;
        const auto lumen = with<&metal_surface_properties::base, &metal_surface_properties::specular, &metal_surface_properties::roughness>(
            face, float4(lumen_light(face.base.rgb, mouth), face.base.a), float4(face.specular.rgb, face.specular.a * mouth), 1.0F);
        return Wood_sample::celled(sheet.state.with<&Surface_state::surface>(phase_mixed(face, lumen, crack.share.value)), sheet.solid, sheet.pore.crossed(crack)).raised(-crack.depth);
    };
    return checks.spacing * checks.width * checks.depth * (ply.ply.thickness - checks.thinnest) > 0.0F ? checked() : sheet.state;
}

// --- [MATS]

[[gnu::always_inline]] inline auto material_panel_substance::flaked(const Laid_ply ply, const Laid_ply under, const Surface_state start, const Surface_state binder, const Dual<2> wet) const
    -> Surface_state {
    const bool last = under.index == ply.index;
    const auto laid = [&](const uint step, const Surface_state below) __attribute__((always_inline)) -> Surface_state {
        const bool deeper = !last && step == 0U;
        const Laid_ply mat = deeper ? under : ply;
        const Surface_location at = deeper ? under.seat(start.stock, ply.turn, ply.top) : start.stock;
        const float scale = metal::exp2(mat.ply.coarsening);
        const auto strands = with<&material_strands::length, &material_strands::width, &material_strands::seed>(
            flakes.chips, flakes.chips.length * scale, flakes.chips.width * scale, branch(flakes.chips.seed, mat.index));
        const Strand_guide guide = straight_guide(at, 0.0F).closing(start.period, rotation(mat.turn));
        const Strand_sample flake = strands.sampled<4U * material_strand_visits>(guide);
        const auto exposed = [&] {
            const float4 draw = unit_draws(flake.element, wood.seed);
            const Dual<2> along = flake.half_length > 0.0F ? flake.run() * flake.half_length : guide.along;
            const Dual<2> across = flake.half_length > 0.0F ? flake.offset() : guide.across;
            const auto lean = rotation(flakes.slicing * (2.0F * draw.x - 1.0F));
            const float span = wood.stem.branches.count > 0U ? metal::max(strands.length, wood.stem.branches.spacing) : strands.length;
            const auto section = metal::transpose(lean) * Dual_vector<2, 2>{{{across, at.along(float3(0.0F, 0.0F, 1.0F))}}};
            const Wood_cut cut{{{{along + span * draw.y, section[0], section[1]}}}, flake.element, flakes.distance * (0.5F + draw.z)};
            const Surface_state sliced = wood.grown(start, cut).state;
            const float3 toned = reflectance_scaled(sliced.surface.base.rgb, float3(lognormal(flakes.shade, normal_quantile(draw.w))));
            const Dual<2> height = flake.height * (1.0F + flakes.raising * wet) - (deeper ? ply.ply.thickness : 0.0F);
            return covered(below,
                sliced.with<&Surface_state::surface, &Surface_state::element>(with<&metal_surface_properties::base>(sliced.surface, float4(toned, 1.0F)), flake.element).raised(height),
                saturate(flake.area()));
        };
        return flake.coverage() > 0.0F ? exposed() : below;
    };
    return fold(Steps<2U>(last ? 1U : 2U), binder.raised(-ply.ply.thickness - (last ? 0.0F : under.ply.thickness)), laid);
}

// --- [FIBERS]

[[gnu::always_inline]] inline auto material_panel_substance::pressed(const Laid_ply ply, const Surface_state start) const -> Surface_state {
    constexpr float random = 0.5F;
    const Surface_location at = start.stock;
    const float upright = metal::abs(at.normal().z);
    const Dual<2> below = -at.along(float3(0.0F, 0.0F, 1.0F));
    const Dual<2> inside = max(min(below, ply.ply.thickness - below), 0.0F);
    const Dual<2> skinned = fibers.skin > 0.0F ? exp(inside * (-1.0F / fibers.skin)) : Dual<2>();
    const Dual<2> density = fibers.core_density + (fibers.face_density - fibers.core_density) * skinned;
    const Dual<2> matted = rough(at, float3(1.0F, 1.0F, 1.0F / fibers.flatness) * fibers.bundle, fibers.hurst, branch(start.element, 5U));
    const Dual<2> solid = saturate(density * (1.0F + fibers.contrast * matted) * (1.0F / wall_density));
    const float3 toned = reflectance_scaled(float3(fibers.body.color), float3(metal::exp(fibers.contrast * matted.value) * safe_div(density.value, fibers.face_density, 1.0F)));
    const float3 sawn = toned * (1.0F - end_shade * random * (1.0F - upright) * (1.0F - solid.value));
    const auto surface = with<&metal_surface_properties::diffuse_roughness>(recolored(fibers.body.surface(), sawn), 1.0F);
    return Wood_sample::celled(start.with<&Surface_state::surface, &Surface_state::constituent>(surface, uint(material_wood_grain)), solid, Lumen_sample{})
        .raised((1.0F - solid) * matted * fibers.fuzz);
}

// --- [PANEL]

[[gnu::always_inline]] inline auto material_panel_sanding::taken(const Surface_location face, const Dual<2> inward, const uint key) const -> Sanded_face {
    const Dual<2> before = unevenness.active() ? unevenness(face, key) : Dual<2>();
    const Dual<2> tipped = edge * reach > 0.0F ? exp(inward * (-1.0F / reach)) * edge : Dual<2>();
    const Dual<2> cut = max(depth + tipped + before, 0.0F);
    return {cut, before - cut};
}

[[gnu::always_inline]] inline auto material_panel_damp::soaked(const Surface_location face, const Dual<2> inward) const -> Dual<2> {
    const Dual<2> drunk = reach > 0.0F ? exp(inward * (-1.0F / reach)) : Dual<2>();
    return max(drunk, places(face));
}

[[gnu::always_inline]] inline auto material_panel::operator()(const Surface_state held) const -> Surface_state {
    constexpr float farthest = 64.0F;
    const Surface_location at = held.stock;
    const Surface_location face = at * float3(1.0F, 1.0F, 0.0F);
    const uint key = held.element ^ layup.seed;
    const Ply_stack stack = layup.whole();
    const Ply_stack strips = band.whole();

    // --- [WORK]

    const float upright = at.normal().z * at.normal().z;
    const Dual<2> inward = min(max(-held.edge, 0.0F), farthest * metal::max3(damp.reach, sanding.reach, strips.depth));
    const Dual<2> wet = damp.soaked(face, inward);
    const Dual<2> swollen = damp.swelling * wet;
    const Sanded_face sanded = sanding.taken(face, inward, branch(key, 1U));
    const float middle = 0.5F * stack.depth;
    const Dual<2> level = middle - (at.along(float3(0.0F, 0.0F, 1.0F)) + middle) / (1.0F + swollen * (1.0F - upright)) + sanded.cut * upright;
    const Dual<2> parting = damp.parting * wet;

    // --- [EDGE]

    const metal::float3x3 axes = surface_axes(at);
    const float2 climb = metric_relief(at, inward).slope;
    const float3 across = safe_normalize(axes[0] * climb.x + axes[1] * climb.y);
    const bool edged = band.plies.count > 0U && metal::length_squared(across) > 0.0F;
    const Dual<2> strip = edged ? shape_coverage(inward - strips.depth) : Dual<2>();
    const auto turned = [&] { return Surface_location::of({{{at.along(metal::cross(axes[2], across)), at.along(axes[2]), -inward}}}); };

    // --- [PLIES]

    const auto bound = [](const material_constituent adhesive, const Surface_state beneath) __attribute__((always_inline)) {
        return beneath.with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::pores, &Surface_state::cells, &Surface_state::pore_depth, &Surface_state::hardness>(
            adhesive.surface(), uint(material_wood_joint), 0.0F, Dual<2>(), 0.0F, adhesive.resistance(beneath.hardness));
    };
    const auto laid = [&](const uint step, const Surface_state body) __attribute__((always_inline)) -> Surface_state {
        const bool outer = step > 0U;
        const material_layup plies = outer ? band : layup;
        const Ply_stack order = outer ? strips : stack;
        const auto formed = [&](const Laid_ply ply, const Surface_state start) __attribute__((always_inline)) -> Surface_state {
            const material_panel_substance substance = substances.first[metal::clamp(ply.ply.substance, 1U, substances.count) - 1U];
            const auto matted = [&]() __attribute__((always_inline)) {
                const Laid_ply next = plies.laid(metal::min(ply.index + 1U, order.count - 1U), order);
                const bool alike = next.ply.body == ply.ply.body && next.ply.substance == ply.ply.substance;
                const Surface_state binder = bound(plies.adhesive, start);
                return substance.flaked(ply, alike ? next : ply, start, binder, wet);
            };
            switch (ply.ply.body) {
            case material_ply_body_sheet:
                return substance.sheeted(ply, start);
            case material_ply_body_mat:
                return matted();
            case material_ply_body_core:
                return substance.pressed(ply, start);
            }
        };
        const Surface_state cut = plies.cut(outer ? held.with<&Surface_state::stock>(turned()) : held, uint(material_wood_joint), formed, outer ? inward : level, outer ? Dual<2>() : parting);
        const auto glued = [&] {
            const Surface_state glue = bound(band.adhesive, held);
            return covered(covered(body, cut, strip), glue, outline_coverage(inward - strips.depth, band.bond));
        };
        return outer ? glued() : cut;
    };
    const Surface_state whole = fold(Steps<2U>(substances.count == 0U ? 0U : strip.value > 0.0F ? 2U : 1U), held, laid);

    // --- [RELIEF]

    const auto blistered = [&] {
        const float sheet = layup.laid(0U, stack).ply.thickness;
        const auto domed = with<&material_layup::dry>(layup, with<&material_patches::border>(layup.dry, 0.25F * layup.dry.size));
        return domed.missed(at, held.element, 0U, parting) * shape_coverage(level - sheet) * damp.blister;
    };
    const Dual<2> lifted = damp.blister > 0.0F && stack.count > 1U ? blistered() : Dual<2>();
    return whole.raised((swollen * (middle - level) + sanded.level + lifted) * (upright * (1.0F - strip)));
}

#endif
