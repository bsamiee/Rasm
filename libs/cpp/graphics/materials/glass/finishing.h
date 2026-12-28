#pragma once

#include "graphics/materials/layouts/fixings.h"
#include "graphics/materials/layouts/unit_finish.h"
#include "graphics/materials/metals/alloys.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/detachment.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/materials/structure/solids.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "sheet.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/structure/ridges.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.3F) SUBJECT(light) material_temper {
    float wave PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Height of the wave the rollers left in the hot sheet, crest to trough") USUAL(0.0F, 0.00013F);
    float wavelength PARAMETER(parameter_unit_meter, 0.0F, 5.0F, "Travel of the sheet over one turn of a roller") USUAL(0.15F, 0.4F);
    float travel PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the sheet travelled through the furnace");
    packed_float2 jets PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between quench jets across the travel and along it, a zero second distance for air slots that run along")
        USUAL(0.0F, 0.08F);
    float retardation PARAMETER(parameter_unit_micrometer, 0.0F, 5.0F, "Distance light of one polarization falls behind the other between jets, 0 for annealed glass") USUAL(0.0F, 0.2F);
    float drift PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Spread of the logarithm of that distance between places") USUAL(0.0F, 0.6F);
    float polarized PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the arriving light that is polarized, most from clear sky a quarter turn from the sun or through a filter") USUAL(0.0F, 1.0F);
    uint32_t seed SEED("Draw of the quench");
    STAGE
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<Pattern_steps, 2> {
        return {{{float2(wave > 0.0F ? wavelength : 0.0F, 0.0F), float2(0.0F), travel}, grid_steps(retardation > 0.0F ? float2(jets) : float2(0.0F), travel + M_PI_2_F)}};
    }
#endif
} material_temper;

// --- [ON_A_FACE]

typedef struct SUBJECT(pattern) material_glass_screen {
    material_fixings dots MEANING("Where its dots stand, counted from the top left corner of a pane, none for a whole face");
    float diameter PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Diameter of a dot, following a ramp where they shrink down a pane") USUAL(0.0F, 0.01F);
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<Pattern_steps, 1> { return {{dots.steps()}}; }

    auto operator()(const Surface_state held) const -> Dual<2>;
#endif
} material_glass_screen;

typedef struct ROLE(finish, 0.2F) SUBJECT(relief) material_etching {
    material_glass_screen screen MEANING("Stencil the face is cut through");
    material_face face MEANING("Pits the acid or the grit leaves. At a roughness of 0 the body keeps its own");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the open stencil that is cut, 0 for a face left alone");
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between islands of a spattered resist, 0 without one") USUAL(0.0002F, 0.003F);
    float hurst PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Hurst exponent of the outline of an island, 1 for smooth bays, 0.4 for ragged ones and 4 for one size alone") USUAL(0.4F, 1.0F);
    float depth PARAMETER(parameter_unit_meter,
        -0.002F,
        0.02F,
        "Matter taken off where it is cut, through a flash of color or a coat to what lies behind it. Below 0 the mold was cut, and its bite stands up on the part") USUAL(-0.0002F, 0.002F);
    float undercut PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Width of the wall around an island over that depth");
    uint32_t seed SEED("Draw of the resist");
#ifdef __METAL_VERSION__
    auto bitten(const Surface_state held) const -> Dual<2>;
#endif
    WEAR
} material_etching;

typedef struct ROLE(finish, 0.5F) SUBJECT(form) material_glass_coating {
    material_glass_screen screen MEANING("Screen, mask or stencil it is laid through");
    material_detachment loss MEANING("Where damp gets behind it and it lets go");
    float halo PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the spoiled rim around a loss") USUAL(0.0F, 0.01F);
    material_constituent body MEANING("Fired enamel, paint or a metal, as silver and aluminum today and an amalgam of tin before 1840");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light that body stops, below 1 for a two-way mirror, 0 for a clear film alone");
    material_constituent spoiled MEANING("The same once air and water reached it, none for one that keeps its color");
    material_tarnish tarnish MEANING("Sulfide that grows on a metal from behind where damp and air reach it, at its full thickness beside a loss");
    float veil PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that thickness grown over metal no loss has reached") USUAL(0.0F, 0.5F);
    material_constituent backing MEANING("Paint behind it, seen where it came away and from the back");
    float thickness PARAMETER(parameter_unit_micrometer, 0.0F, 1000.0F, "Thickness of the body with the paint behind it, which stands up on the near face and which a scratch has to go through")
        USUAL(10.0F, 60.0F);
    float film PARAMETER(parameter_unit_micrometer, 0.0F, 10.0F, "Thickness of a clear film that colors light by interference, 0 for none") USUAL(0.05F, 1.0F);
    float film_ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Refractive index of that film") USUAL(1.35F, 2.6F);
    float film_drift PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Spread of the logarithm of its thickness between places") USUAL(0.0F, 0.4F);
    float film_reach PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between thick places and thin ones") USUAL(0.005F, 0.3F);
    float depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Glass in front of the body over the thickness of the pane, 0 on the near face and 1 on the far one");
    uint32_t side PARAMETER(parameter_unit_one, 0, 1, "Side in view: the body through the glass at 0, the paint behind it at 1");
    uint32_t seed MEANING("Draw of the film");
    STAGE
} material_glass_coating;

// --- [AROUND_A_PANE]

typedef struct ROLE(finish, 0.1F) SUBJECT(light) material_glass_edge {
    material_bevel bevel MEANING("Arris or bevel cut on a free edge, past which no glass stands, and the shells broken from it");
    float lean PARAMETER(parameter_unit_radian, -1.2F, 1.2F, "Angle the edge leans from square, above 0 where its foot stands out past the face");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness the wheel left on the edge and its bevel, 0 once polished to mirror the scene") USUAL(0.0F, 0.6F);
    STAGE
} material_glass_edge;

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
    material_roughness sag MEANING("Bulge the panel took as its lead crept between the bars that hold it. The lead follows it and each piece leans with it whole") PER_SURFACE;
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

[[gnu::always_inline]] inline auto material_temper::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location at = held.stock;
    const float pixel = at.footprint();
    const auto rolled = [&] {
        const Dual<2> phase = plane_axis(at, metal::transpose(repeating(spacings()[0], held.period).stated)[0]) * (math_tau / wavelength);
        const float cosine = metal::cos(phase.value);
        return phase.mapped(cosine, -metal::sin(phase.value), -cosine) * (0.5F * wave * frequency_clamp(pixel / wavelength));
    };
    const auto strained = [&] {
        constexpr float grouped = 4.0F;
        const auto& surface = held.surface;
        const float2 place = repeating(spacings()[1], held.period).stated * at.point.xy;
        const auto between = [&](const float way, const float pitch) {
            const float sine = metal::sinpi(way / pitch);
            return pitch > 0.0F ? metal::mix(0.5F, sine * sine, frequency_clamp(pixel / pitch)) : 0.0F;
        };
        const float cooled = (1.0F - between(place.x, jets.x)) * (1.0F - between(place.y, jets.y));
        const float3 crossed = metal::sinpi(retardation * (1.0F - cooled) * uneven(at, grouped * metal::max(jets.x, jets.y), drift, seed).value / rgb_wavelengths);
        const float3 seen = 1.0F - polarized * crossed * crossed;
        const float3 cleared = surface.transmission.rgb * metal::powr(seen, float3(safe_div(surface.transmission_depth, surface.thickness)));
        return with<&metal_surface_properties::transmission, &metal_surface_properties::specular>(
            surface, float4(cleared, surface.transmission.a), float4(surface.specular.rgb * seen, surface.specular.a));
    };
    const Surface_state waved = wave * wavelength > 0.0F ? held.raised(rolled()) : held;
    return retardation * polarized > 0.0F ? waved.with<&Surface_state::surface>(strained()) : waved;
}

// --- [ON_A_FACE]

[[gnu::always_inline]] inline auto material_glass_screen::operator()(const Surface_state held) const -> Dual<2> {
    const auto dotted = [&] {
        return dots.on(from_corner(held), held.period, held.object).near(Dual<2>(), [&](const Dual<2> open, const Fixing dot) { return max(open, dot.covered(0.5F * diameter)); });
    };
    return dots.spacing.x > 0.0F && dots.spacing.y > 0.0F ? dotted() : Dual<2>(1.0F);
}

[[gnu::always_inline]] inline auto material_etching::bitten(const Surface_state held) const -> Dual<2> {
    const auto resisted = [&] {
        const Dual<2> resist = rough(held.stock, pitch, hurst, seed);
        return patches(resist, share, metal::length(resist.slope) * safe_div(undercut * metal::abs(depth), held.stock.footprint()));
    };
    return share > 0.0F ? screen(held) * (pitch > 0.0F ? resisted() : Dual<2>(share)) : Dual<2>();
}

[[gnu::always_inline]] inline auto material_etching::lost(const Surface_state held) const -> Dual<2> { return depth > 0.0F ? bitten(held) * depth : Dual<2>(); }

[[gnu::always_inline]] inline auto material_etching::operator()(const Surface_state held, const Dual<2>) const -> Surface_state {
    const Dual<2> open = bitten(held);
    const auto worked = with<&metal_surface_properties::roughness>(held.surface, face.roughness > 0.0F ? face.roughness : held.surface.roughness);
    return held.replaced(worked, open, held.constituent, held.pores).raised(open * (face(held.stock, face.seed) + metal::max(-depth, 0.0F)));
}

[[gnu::always_inline]] inline auto material_glass_coating::operator()(const Surface_state held) const -> Surface_state {
    const auto coated = [&] {
        constexpr float micrometer = 1.0e-6F;
        const Dual<2> worn = held.surroundings.worn;
        const float covered = side > 0U ? 0.0F : depth * (held.surface.thickness + worn.value);
        const Dual<2> open = screen(held);
        const Dual<2> area = open * shape_coverage(worn - covered - thickness * micrometer);
        const Layer_loss lost = loss.lost(held);
        const float gone = lost.share.value;
        const float bitten = lost.beside(halo).value;
        const auto matter = [&](const material_constituent made) {
            return with<&metal_surface_properties::fluorescence>(made.surface(beneath(held.surface, float3(1.0F))), held.surface.fluorescence * float4(float3(1.0F), depth));
        };
        const auto painted = [&] {
            const auto aged = spoiled.stated() ? phase_mixed(matter(body), matter(spoiled), bitten) : matter(body);
            const auto sulfide = with<&material_tarnish::thickness>(tarnish, tarnish.thickness * metal::mix(veil, 1.0F, bitten));
            const auto reached = with<&Surface_surroundings::worn>(held.surroundings, held.surroundings.worn * (1.0F - depth));
            const auto sound = body.metalness > 0.0F ? sulfide.over(held.with<&Surface_state::surface, &Surface_state::surroundings>(aged, reached), 0.0F).surface : aged;
            return behind_glass(held, depth, phase_mixed(sound, matter(backing), gone), area * share, gone > 0.5F ? material_glass_constituent_backing : material_glass_constituent_coating)
                .with<&Surface_state::oxide>(metal::max(held.oxide, bitten * area.value))
                .raised(area * (1.0F - lost.share) * (thickness * micrometer * (1.0F - depth)));
        };
        const Surface_state laid = share <= 0.0F ? held : side > 0U ? held.replaced(matter(backing), area * share, material_glass_constituent_backing) : painted();
        const auto filmed = [&] {
            const Dual<2> grown = uneven(held.stock, film_reach, film_drift, seed) * film - worn * (1.0F / micrometer);
            const auto colored = with<&metal_surface_properties::film_weight, &metal_surface_properties::film_thickness, &metal_surface_properties::film_ior>(
                laid.surface, 1.0F, metal::max(grown.value, 0.0F), film_ior);
            return laid.replaced(colored, open * (1.0F - lost.share) * shape_coverage(-grown), laid.constituent, laid.pores);
        };
        return film > 0.0F ? filmed() : laid;
    };
    return share > 0.0F || film > 0.0F ? coated() : held;
}

// --- [AROUND_A_PANE]

[[gnu::always_inline]] inline auto material_glass_edge::operator()(const Surface_state held) const -> Surface_state {
    const auto worked = [&] {
        const Surface_state cut = held >> bevel;
        const float width = bevel.section.width;
        const float inside = unit_coverage(cut.edge).value;
        const float ground = width > 0.0F ? inside * unit_coverage(-(cut.edge + width)).value * (1.0F - cut.wear) : 0.0F;
        const auto milled = phase_mixed(cut.surface, with<&metal_surface_properties::roughness>(cut.surface, roughness), ground);
        const Surface_wall wall = Surface_wall{max(-cut.edge, 0.0F), lean, roughness}.nearer(cut.pieces.through.wall);
        return cut.with<&Surface_state::surface, &Surface_state::pieces>(
            with<&metal_surface_properties::opacity>(milled, milled.opacity * inside), with<&Surface_pieces::through>(cut.pieces, with<&Surface_piece::wall>(cut.pieces.through, wall)));
    };
    return bevel.section.width > 0.0F || bevel.section.chips.share > 0.0F || roughness > 0.0F || lean != 0.0F ? worked() : held;
}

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
        const Surface_state cast = held.with<&Surface_state::stock, &Surface_state::element, &Surface_state::part, &Surface_state::pieces>(held.site, 0U, 0U, Surface_pieces{});
        const Surface_state leaf = cast.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat, &Surface_state::constituent>(
            phase_mixed(metal.surface(), solder.surface(), soldered.value), top, top, soldered.value > 0.5F ? uint(material_glass_constituent_solder) : uint(material_glass_constituent_came));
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
