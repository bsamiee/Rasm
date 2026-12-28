#pragma once

#include "forming.h"
#include "graphics/materials/layouts/joints.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/weathering/liquids.h"
#include "graphics/shading/fields/rows.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "sheet.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/materials/structure/sections.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_glass_color {
    packed_float3 absorption PARAMETER(parameter_unit_per_meter, 0.0F, 1000000.0F, "Light the glass absorbs per channel, linear Rec.709") USUAL(0.0F, 2000.0F);
    float scattering PARAMETER(parameter_unit_per_meter, 0.0F, 1000000.0F, "Light it turns aside, 0 for a clear color") USUAL(0.0F, 5000.0F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Pieces cut from it, over the sum of all shares");
} material_glass_color;

ROWS(material_glass_color);

typedef struct material_came {
    material_constituent metal MEANING("Lead, zinc, brass or copper foil, its relief the rise of its crown above the glass");
    material_constituent solder MEANING("Solder at a crossing, its relief the rise of the blob above the crown");
    material_constituent cement MEANING("Cement brushed under the leaf, its relief the height it stands on the glass");
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Breadth of the leaf over both pieces, 0 for no came") USUAL(0.003F, 0.0127F);
    float fullness PARAMETER(parameter_unit_one, 0.1F, 64.0F, "Exponent of its section: 2 round, more flatter") USUAL(2.0F, 12.0F);
    float blob PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Radius of the solder at a crossing, 0 for none") USUAL(0.003F, 0.012F);
    float smear PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Breadth of the cement that shows beside the leaf") USUAL(0.0F, 0.002F);
#ifdef __METAL_VERSION__
    auto over(const Surface_state piece, const Surface_state unit, const float heart) const -> Surface_state;
#endif
} material_came;

typedef struct material_spacer {
    material_constituent bar MEANING("Bar that holds two panes apart");
    material_constituent seal MEANING("Sealant between the bar and the edge");
    float inset PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance from the edge of the pane to the bar") USUAL(0.003F, 0.012F);
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Breadth of the bar seen through the glass, 0 for none") USUAL(0.005F, 0.012F);
    float perforation PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between the holes the drying agent breathes through, 0 for none") USUAL(0.0F, 0.01F);
    float hole PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Diameter of a hole") USUAL(0.0003F, 0.0015F);
#ifdef __METAL_VERSION__
    auto over(const Surface_state piece, const float behind, const float rise) const -> Surface_state;
#endif
} material_spacer;

typedef struct ROLE(substance, 1.0F) material_glazing {
    material_units units;
    material_glass glass MEANING("Near pane, or the near wall of a hollow block");
    material_glass second MEANING("Far pane or wall across the cavity, 0 thick for none");
    float cavity PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth of the space between them, and the distance a scene stands their surfaces apart") USUAL(0.006F, 0.1F);
    uint32_t surface PARAMETER(parameter_unit_one, 0, 4, "Face in view as glaziers count them from outside in: 1 and 2 on the near pane, 3 and 4 on the far one, 0 the whole unit on one face");
    material_spacer spacer;
    material_condensation fog MEANING("Water on the two faces inside a unit whose seal has failed");
    float fog_reach PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Height above the sill by which the fog has thinned to a third, 0 for an even one") USUAL(0.0F, 0.6F);
    material_glass_color_rows palette MEANING("Colors the pieces are cut from, none keeping the glass of the pane");
    float tint_spread PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation between pieces of the logarithm of the light they absorb") USUAL(0.0F, 0.4F);
    float bleed PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance inside a piece over which fused color thins toward its border, 0 for a cut edge") USUAL(0.0F, 0.004F);
    material_came came;
    material_joint joint;
    material_constituent filler MEANING("Mortar or sealant between units");
    float rim PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Breadth of the seam or flange along each edge, 0 for none");
    float rim_depth PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Further glass light crosses there");
#ifdef __METAL_VERSION__
    auto dyed(const material_constituent melt, const Surface_state unit) const -> material_constituent;
#endif
    STAGE
} material_glazing;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PIECES]

[[gnu::always_inline]] inline auto material_glazing::dyed(const material_constituent melt, const Surface_state unit) const -> material_constituent {
    const float4 draw = unit_draws(unit.element, units.seed, 1U);
    const Steps<field_rows_limit> colors(palette.count);
    const auto weight = [&](const uint index) { return palette.first[index].share; };
    const float total = fold(colors, 0.0F, [&](const uint index, const float held) { return held + weight(index); });
    const auto cut = [&] {
        const material_glass_color color = palette.first[weighted_index(colors, draw.x, total, weight)];
        return melt.attenuating(float3(color.absorption), float3(color.scattering), melt.asymmetry);
    };
    const material_constituent chosen = (total > 0.0F ? cut() : melt).solved();
    const float strength = metal::exp(tint_spread * normal_quantile(draw.y)) * (bleed > 0.0F ? 1.0F - 0.5F * metal::exp(metal::min(unit.edge.value, 0.0F) / bleed) : 1.0F);
    return chosen.attenuating(float3(chosen.absorption) * strength, float3(chosen.scattering), chosen.asymmetry);
}

// --- [JOINERY]

[[gnu::always_inline]] inline auto material_came::over(const Surface_state piece, const Surface_state unit, const float heart) const -> Surface_state {
    const auto leaded = [&] {
        const float pixel = unit.site.footprint();
        const Dual<2> away = 0.5F * heart - unit.edge;
        const Dual<2> crossing = length(0.5F * heart - unit.corner.across.field(), 0.5F * heart - unit.corner.along.field());
        const Dual<2> soldered = blob > 0.0F ? coverage(crossing - blob) * unit.corner.visibility : Dual<2>();
        const Dual<2> risen = blob > 0.0F ? mound<2>(crossing, 0.6F * blob, pixel) * (solder.relief * unit.corner.visibility) : Dual<2>();
        const Dual<2> top = unit.bed + power_cap(away * (2.0F / width), fullness, false) * metal.relief + risen;
        const auto face = phase_mixed(metal.surface(), solder.surface(), soldered.value);
        const Surface_state leaf =
            unit.with<&Surface_state::stock, &Surface_state::surface, &Surface_state::height, &Surface_state::coat, &Surface_state::constituent, &Surface_state::element, &Surface_state::part>(
                unit.site, face, top, top, soldered.value > 0.5F ? uint(material_glass_constituent_solder) : uint(material_glass_constituent_came), 0U, 0U);
        const Dual<2> brushed = smear > 0.0F ? coverage(away - 0.5F * width - smear) : Dual<2>();
        const Surface_state cemented = piece.replaced(cement.surface(beneath(piece.surface, float3(1.0F))), brushed, material_glass_constituent_filler).raised(brushed * cement.relief);
        return covered(cemented, leaf, coverage(blob > 0.0F ? min(away - 0.5F * width, crossing - blob) : away - 0.5F * width)).with<&Surface_state::edge, &Surface_state::gap_depth>(unit.edge, 0.0F);
    };
    return width > 0.0F ? leaded() : piece;
}

[[gnu::always_inline]] inline auto material_spacer::over(const Surface_state piece, const float behind, const float rise) const -> Surface_state {
    const auto held_apart = [&] {
        const auto& unit = piece.unit;
        const float2 half_extent = float3(unit.half_extent).xy;
        const float2 left = half_extent - metal::abs(unit.within.point.xy);
        const Dual<2> along = plane_axis(unit.within, left.x < left.y ? float2(0.0F, 1.0F) : float2(1.0F, 0.0F));
        const Dual<2> from_bar = piece.edge + inset;
        const Dual<2> barred = unit_coverage(from_bar) * unit_coverage(-(from_bar + width));
        const Dual<2> sealed = unit_coverage(-from_bar) * unit_coverage(piece.edge);
        const Dual<2> breathing = perforation > 0.0F && hole > 0.0F ? coverage(length(from_bar + 0.5F * width, along - metal::rint(along.value / perforation) * perforation) - 0.5F * hole) : Dual<2>();
        const auto host = beneath(piece.surface, float3(1.0F));
        const float3 passed = material_constituent::of(piece.surface).transmitted(2.0F * behind).rgb;
        const auto beheld = [&](const metal_surface_properties found) { return behind > 0.0F ? overlaid(found, passed, piece.surface.ior, piece.surface.roughness, 0.0F) : found; };
        const auto bored = phase_mixed(bar.surface(host), beneath(host, float3(0.0F)), breathing.value);
        const Dual<2> covering = barred + sealed;
        return piece.replaced(beheld(seal.surface(host)), sealed, material_glass_constituent_seal)
            .replaced(beheld(bored), barred, material_glass_constituent_spacer)
            .raised(covering * rise)
            .with<&Surface_state::height>(piece.height + covering * rise - behind * float(covering.value > 0.5F));
    };
    return width > 0.0F ? held_apart() : piece;
}

// --- [GLAZING]

[[gnu::always_inline]] inline auto material_glazing::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state unit = units.laid(held);
    const bool inner = surface == 2U || surface == 3U;
    const Glass_stack across = second.stacked();
    const material_glass chosen = surface > 2U ? second : glass;
    const float behind = surface == 0U ? across.thickness + across.front : 0.0F;
    const float flange = rim > 0.0F ? unit_coverage(-unit.edge - rim, 0.5F * rim).value * rim_depth : 0.0F;
    const auto melt = with<&material_solid::matrix, &material_solid::thickness>(chosen.sheet, dyed(chosen.sheet.matrix, unit), chosen.sheet.thickness + behind + flange);
    const auto disc = with<&material_glass_spin::seed>(chosen.spin, chosen.spin.seed ^ unit.element);
    const auto pane = with<&material_glass::sheet, &material_glass::spin, &material_glass::side, &material_glass::pane>(
        chosen, melt, disc, surface > 0U ? 1U - (surface & 1U) : chosen.side, behind > 0.0F ? 1U : chosen.pane);
    const Surface_state formed = unit.with<&Surface_state::stock>(chosen.spin.radius > 0.0F ? unit.unit.within * wall_axes : unit.stock) >> pane;
    const Surface_state framed = spacer.over(formed, inner ? 0.0F : chosen.sheet.thickness, inner ? 0.5F * cavity : 0.0F);
    const auto fogged = [&] {
        const float above = unit.unit.half_extent.y + unit.unit.within.point.y;
        const float left = metal::exp(-safe_div(metal::max(above, 0.0F), fog_reach));
        return framed >> with<&material_condensation::coverage>(fog, fog.coverage * left);
    };
    const Surface_state piece = inner && fog.coverage > 0.0F ? fogged() : framed;
    const auto bedded = [&] {
        const Surface_state sealed = joint.bedded(unit).with<&Surface_state::surface, &Surface_state::constituent>(filler.surface(), uint(material_glass_constituent_filler)).raised(filler.relief);
        return pointed(piece, sealed);
    };
    const float2 gaps(units.joint);
    const float heart = metal::min(gaps.x, gaps.y) > 0.0F ? metal::min(gaps.x, gaps.y) : metal::max(gaps.x, gaps.y);
    return pierced(came.width > 0.0F ? came.over(piece, unit, heart) : bedded());
}

#endif
