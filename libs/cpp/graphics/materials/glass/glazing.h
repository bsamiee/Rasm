#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "sheet.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/structure/ridges.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.3F) SUBJECT(joints) material_came {
    material_constituent metal MEANING("Lead, zinc, brass or copper foil");
    material_constituent solder MEANING("Solder at a crossing");
    material_constituent cement MEANING("Cement brushed under the leaf");
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Breadth of the leaf over both pieces, 0 for no came") USUAL(0.003F, 0.0127F);
    float heart PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Thickness of the heart between two pieces, the joint they are laid with") USUAL(0.001F, 0.003F);
    float fullness PARAMETER(parameter_unit_one, 0.1F, 64.0F, "Exponent of its section: 2 round, more flatter") USUAL(2.0F, 12.0F);
    float crown PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Rise of the middle of the leaf above the glass") USUAL(0.0008F, 0.002F);
    float blob PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Radius of the solder at a crossing, 0 for none") USUAL(0.003F, 0.012F);
    float swell PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Rise of that solder above the crown") USUAL(0.0F, 0.0015F);
    float smear PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Breadth of the cement that shows beside the leaf") USUAL(0.0F, 0.002F);
    float fillet PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height that cement stands on the glass") USUAL(0.0F, 0.0005F);
    material_roughness sag MEANING("Bulge the panel took as its lead crept between the bars that hold it. The lead follows it and each piece leans with it whole");
    float mended PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the cracked pieces mended with a strap of the same leaf along the break") USUAL(0.0F, 0.5F);
    uint32_t seed SEED("Draw of the bulge and the mending");
    STAGE
} material_came;

typedef struct ROLE(finish, 1.0F) SUBJECT(joints) material_spacer {
    material_constituent bar MEANING("Bar that holds two panes apart");
    material_constituent seal MEANING("Sealant between the bar and the edge");
    float inset PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance from the edge of the pane to the bar") USUAL(0.003F, 0.012F);
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Breadth of the bar seen through the glass, 0 for none") USUAL(0.005F, 0.012F);
    float perforation PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between the holes the drying agent breathes through, 0 for none") USUAL(0.0F, 0.01F);
    float hole PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Diameter of a hole") USUAL(0.0003F, 0.0015F);
    float depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Glass in front of it over the thickness of the pane, 1 behind the pane and 0 on the face in view");
    float rise PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Height it stands over the face in view, half the cavity where a scene holds both panes") USUAL(0.0F, 0.05F);
    STAGE
} material_spacer;

typedef struct ROLE(finish, 1.0F) SUBJECT(form) material_framing {
    material_constituent body MEANING("Anodized or painted metal, or wood");
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Breadth of its lip over the edge of each piece, 0 for none") USUAL(0.008F, 0.05F);
    float rise PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height of the lip above the glass") USUAL(0.001F, 0.02F);
    STAGE
} material_framing;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_came::operator()(const Surface_state held) const -> Surface_state {
    const auto leaded = [&] {
        const float core = 0.5F * heart;
        const Dual<2> beside = core - held.edge;
        const Dual<2> crossing = length(core - held.corner.across.field(), core - held.corner.along.field());
        const Dual<2> soldered = blob > 0.0F ? shape_coverage(crossing - blob) * held.corner.visibility : Dual<2>();
        const Dual<2> risen = blob > 0.0F ? mound<2>(crossing, 0.6F * blob, held.site.footprint()) * (swell * held.corner.visibility) : Dual<2>();
        const bool strapped = unit_draws(held.unit.own.element, seed, 1U).x < mended;
        const Dual<2> away = strapped ? min(beside, held.pieces.crack.distance.field()) : beside;

        const auto bulged = [&](const Surface_location at) { return sag(at, branch(seed, 2U)); };
        const Dual<2> bulge = sag.active() ? bulged(held.site) : Dual<2>();
        const Surface_piece piece = held.unit.piece(held.edge);
        const auto leaned = [&]() -> Dual<2> {
            const float2 middle(piece.middle);
            const Dual<2> seat = bulged(held.site.shifted(held.site.dx * middle.x + held.site.dy * middle.y));
            return {seat.value - metal::dot(seat.slope, middle), seat.slope};
        };
        const Surface_state glass = held.raised(sag.active() && piece.shaped() ? leaned() : bulge);
        const Dual<2> brushed = smear > 0.0F ? shape_coverage(away - 0.5F * width - smear) : Dual<2>();
        const Surface_state cemented = glass.replaced(cement.surface(beneath(held.surface, float3(1.0F))), brushed, material_glass_constituent_filler).raised(brushed * fillet);

        const Dual<2> top = held.bed + crowned(fullness, true)(away * (2.0F / width)) * crown + risen + bulge;
        const Surface_state leaf = held.with<&Surface_state::stock,
            &Surface_state::surface,
            &Surface_state::height,
            &Surface_state::coat,
            &Surface_state::constituent,
            &Surface_state::element,
            &Surface_state::part,
            &Surface_state::pieces>(held.site,
            phase_mixed(metal.surface(), solder.surface(), soldered.value),
            top,
            top,
            soldered.value > 0.5F ? uint(material_glass_constituent_solder) : uint(material_glass_constituent_came),
            0U,
            0U,
            Surface_pieces{});
        return covered(cemented, leaf, shape_coverage(blob > 0.0F ? min(away - 0.5F * width, crossing - blob) : away - 0.5F * width))
            .with<&Surface_state::edge, &Surface_state::gap_depth>(held.edge, 0.0F);
    };
    return width > 0.0F && metal::isfinite(held.bed.value) ? leaded() : held;
}

[[gnu::always_inline]] inline auto material_spacer::operator()(const Surface_state held) const -> Surface_state {
    const auto barred = [&] {
        const auto& within = held.unit.within;
        const float2 left = float3(held.unit.half_extent).xy - metal::abs(within.point.xy);
        const Dual<2> along = plane_axis(within, left.x < left.y ? float2(0.0F, 1.0F) : float2(1.0F, 0.0F));
        const Dual<2> from_bar = held.edge + inset;
        const Dual<2> under_bar = unit_coverage(from_bar) * unit_coverage(-(from_bar + width));
        const Dual<2> under_seal = unit_coverage(-from_bar) * unit_coverage(held.edge);
        const Dual<2> breathing =
            perforation > 0.0F && hole > 0.0F ? shape_coverage(length(from_bar + 0.5F * width, along - metal::rint(along.value / perforation) * perforation) - 0.5F * hole) : Dual<2>();
        const auto host = beneath(held.surface, float3(1.0F));
        const Surface_state sealed = behind_glass(held, depth, seal.surface(host), under_seal, material_glass_constituent_seal);
        return behind_glass(sealed, depth, phase_mixed(bar.surface(host), beneath(host, float3(0.0F)), breathing.value), under_bar, material_glass_constituent_spacer)
            .raised((under_bar + under_seal) * rise);
    };
    return width > 0.0F ? barred() : held;
}

[[gnu::always_inline]] inline auto material_framing::operator()(const Surface_state held) const -> Surface_state {
    const auto framed = [&] {
        const Dual<2> lip = unit_coverage(-held.edge - width);
        const Dual<2> top = held.coat + rise;
        return held.replaced(body.surface(), lip, material_glass_constituent_frame).with<&Surface_state::height, &Surface_state::coat>(mix(held.height, top, lip), mix(held.coat, top, lip));
    };
    return width > 0.0F && held.edge.value > -FLT_MAX ? framed() : held;
}

#endif
