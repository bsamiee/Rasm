#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/breakage/detachment.h"
#include "graphics/materials/layouts/unit_finish.h"
#include "graphics/materials/metals/alloys.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/materials/tooling/embossing.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/surfaces/sheets.h"

#include "pane.h"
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
    auto spacings() const -> metal::array<shading_pattern_steps, 2> {
        return {{{float2(wave > 0.0F ? wavelength : 0.0F, 0.0F), float2(0.0F), travel}, grid_steps(retardation > 0.0F ? float2(jets) : float2(0.0F), travel + M_PI_2_F)}};
    }
#endif
} material_temper;

// --- [ON_A_FACE]

typedef struct ROLE(finish, 0.5F) SUBJECT(form) material_glass_coating {
    material_shapes screen MEANING("Openings of the screen, mask or stencil it is laid through, none for a whole face");
    material_marks_rows pits MEANING("Where the glass was eaten away, the coating then a crust inside the pits and its spoiled color the rim");
    material_roughness crust MEANING("Relief of the grains in the crust");
    material_detachment loss MEANING("Where damp gets behind it and it lets go");
    float halo PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the spoiled rim around a loss or inside a pit") USUAL(0.0F, 0.01F);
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
    uint32_t seed SEED("Draw of the film");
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
    float rise PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Height it stands on the far pane, the cavity where the near one is laid in front and half of it where a scene holds both")
        USUAL(0.0F, 0.05F);
    STAGE
} material_spacer;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_temper::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location at = held.stock;
    const float pixel = at.footprint();
    const auto rolled = [&] {
        const Dual<2> phase = plane_axis(at, metal::transpose(repeating(spacings()[0], held.period.on(at)).stated)[0]) * (math_tau / wavelength);
        return cos(phase) * (0.5F * wave * frequency_clamp(pixel / wavelength));
    };
    const auto strained = [&]() __attribute__((always_inline)) {
        constexpr float grouped = 4.0F;
        const auto& surface = held.surface;
        const float2 place = repeating(spacings()[1], held.period.on(at)).stated * at.point.xy;
        const auto between = [&](const float way, const float pitch) {
            const float sine = metal::sinpi(safe_div(way, pitch));
            return pitch > 0.0F ? metal::mix(0.5F, sine * sine, frequency_clamp(pixel / pitch)) : 0.0F;
        };
        const float cooled = (1.0F - between(place.x, jets.x)) * (1.0F - between(place.y, jets.y));
        const float3 crossed = metal::sinpi(retardation * (1.0F - cooled) * uneven(at, grouped * metal::max(jets.x, jets.y), drift, seed).value / rgb_wavelengths);
        const float3 seen = 1.0F - polarized * crossed * crossed;
        return with<&shading_surface_properties::specular>(graphics::shading::stained_through(surface, seen), float4(surface.specular.rgb * seen, surface.specular.a));
    };
    const Surface_state waved = wave * wavelength > 0.0F ? held.raised(rolled()) : held;
    return retardation * polarized * metal::max(jets.x, jets.y) > 0.0F ? waved.with<&Surface_state::surface>(strained()) : waved;
}

// --- [ON_A_FACE]

[[gnu::always_inline]] inline auto material_glass_coating::operator()(const Surface_state held) const -> Surface_state {
    const auto coated = [&]() __attribute__((always_inline)) {
        constexpr float micrometer = 1.0e-6F;
        const Dual<2> worn = held.surroundings.worn;
        const float covered = side > 0U ? 0.0F : depth * (held.surface.thickness + worn.value);
        struct Crust {
            Impression marks;
            float interior;
        };
        const auto [eaten, interior] = fold(Steps<field_rows_limit>(pits.count), Crust{}, [&](const uint i, const Crust& before) __attribute__((always_inline)) -> Crust {
            const material_marks grade = pits.first[i];
            const Impression fresh = grade.landed(held.stock, 0.0F, Even_content{}, 1.0F, 0.0F);
            const float pressed = metal::saturate(fresh.pressed.value);
            const auto remaining = [&] {
                const float width = grade.size * metal::exp2(-grade.stretch);
                const float seen = metal::isfinite(fresh.wall.value) ? frequency_clamp(held.stock.footprint() / width) : 0.0F;
                const float near = seen > 0.0F ? metal::min(pressed, shape_coverage(fresh.wall + halo).value) : 0.0F;
                const auto distant = [&] {
                    const float least = grade.least;
                    const float margin = 2.0F * halo / width;
                    const auto inside = [&](const float inset) {
                        const float high = metal::fdim(1.0F, inset);
                        const float low = metal::fdim(least, inset);
                        const float span = metal::saturate(safe_div(high, 1.0F - least, 1.0F));
                        return span * (high * high + high * low + low * low);
                    };
                    const float2 areas = fold(Steps<material_mark_halvings>(grade.halvings), float2(inside(margin), 1.0F), [&](const uint level, const float2 sum) {
                        return sum + metal::powr(grade.abundance, float(level + 1U)) * float2(inside(metal::ldexp(margin, int(level + 1U))), 1.0F);
                    });
                    const float norm = areas.y * (1.0F + least + least * least);
                    return areas.x <= 0.0F ? 0.0F : pressed < 1.0F ? -expm1(log1p(-pressed) * (areas.x / norm)) : 1.0F;
                };
                return seen < 1.0F ? metal::mix(distant(), near, seen) : near;
            };
            const float core = halo > 0.0F && pressed > 0.0F ? remaining() : pressed;
            return {before.marks.joined(fresh, grade.ridge), metal::mix(before.interior, 1.0F, core)};
        });
        const Dual<2> mask = screen(held);
        const Dual<2> open = mask * (pits.count > 0U ? eaten.pressed : Dual<2>(1.0F));
        const Dual<2> hollow = pits.count > 0U ? max(-eaten.rise, 0.0F) : Dual<2>();
        const Dual<2> area = open * (1.0F - held.surroundings.pierced(covered + thickness * micrometer + hollow));
        const Layer_loss lost = loss.lost(held);
        const float gone = lost.share.value;
        const float bitten = pits.count > 0U ? metal::saturate(safe_div(eaten.pressed.value - interior, eaten.pressed.value)) : lost.beside(halo).value;
        const auto matter = [&](const material_constituent& made) __attribute__((always_inline)) {
            return with<&shading_surface_properties::fluorescence>(made.surface(held.surface), held.surface.fluorescence * float4(float3(1.0F), depth));
        };
        const auto painted = [&]() __attribute__((always_inline)) {
            const auto base = matter(body);
            const auto aged = spoiled.stated() && bitten > 0.0F ? phase_mixed(base, matter(spoiled), bitten) : base;
            const auto sulfide = with<&material_tarnish::thickness>(tarnish, tarnish.thickness * metal::mix(veil, 1.0F, bitten));
            const auto reached = with<&Surface_surroundings::worn>(held.surroundings, held.surroundings.worn * (1.0F - depth));
            const auto sound = body.metalness > 0.0F ? sulfide.over(held.with<&Surface_state::surface, &Surface_state::surroundings>(aged, reached), 0.0F).surface : aged;
            const auto repaired = gone > 0.0F ? phase_mixed(sound, matter(backing), gone) : sound;
            return behind_glass(held, depth, repaired, area * share, gone > 0.5F ? material_glass_constituent_backing : material_glass_constituent_coating)
                .with<&Surface_state::oxide>(metal::max(held.oxide, bitten * area.value))
                .raised(area * (1.0F - lost.share) * (thickness * micrometer * (1.0F - depth)));
        };
        const Surface_state laid = share <= 0.0F ? held : side > 0U ? held.replaced(matter(backing), area * share, material_glass_constituent_backing) : painted();
        const auto filmed = [&]() __attribute__((always_inline)) {
            const Layer_section grown = Layer_section::remaining(uneven(held.stock, film_reach, film_drift, seed) * (film * micrometer) - worn);
            const auto colored = with<&shading_surface_properties::film_weight, &shading_surface_properties::film_thickness, &shading_surface_properties::film_ior>(
                laid.surface, 1.0F, grown.thickness.value / micrometer, film_ior);
            return laid.replaced(colored, open * (1.0F - lost.share) * grown.area, laid.constituent, laid.pores, laid.color_ior);
        };
        const Surface_state coated_face = film > 0.0F ? filmed() : laid;
        const auto pitted = [&]() __attribute__((always_inline)) {
            const Dual<2> relief = crust.active() ? crust(held.stock, seed) * area * (1.0F - bitten) : Dual<2>();
            const Dual<2> sunk = max(min(-max(hollow - worn, 0.0F) * mask + relief, 0.0F), -held.surface.thickness);
            const float left = metal::max(coated_face.surface.thickness + sunk.value, 0.0F);
            return coated_face.raised(sunk).with<&Surface_state::surface, &Surface_state::recess>(with<&shading_surface_properties::thickness>(coated_face.surface, left), held.recess - sunk);
        };
        return pits.count > 0U ? pitted() : coated_face;
    };
    return share > 0.0F || film > 0.0F ? coated() : held;
}

// --- [AROUND_A_PANE]

[[gnu::always_inline]] inline auto material_glass_edge::operator()(const Surface_state held) const -> Surface_state {
    const auto worked = [&]() __attribute__((always_inline)) {
        const Surface_state cut = held >> bevel;
        const float width = bevel.section.width;
        const float inside = unit_coverage(cut.edge).value;
        const float ground = width > 0.0F ? inside * unit_coverage(-(cut.edge + width)).value * (1.0F - cut.wear) : 0.0F;
        const auto milled = phase_mixed(cut.surface, with<&shading_surface_properties::roughness>(cut.surface, roughness), ground);
        const Surface_wall wall = Surface_wall{max(-cut.edge, 0.0F), lean, roughness}.nearer(cut.pieces.through.wall);
        return cut.with<&Surface_state::surface, &Surface_state::pieces>(
            with<&shading_surface_properties::opacity>(milled, milled.opacity * inside), with<&Surface_pieces::through>(cut.pieces, with<&Surface_piece::wall>(cut.pieces.through, wall)));
    };
    return bevel.section.width > 0.0F || bevel.section.chips.share > 0.0F || roughness > 0.0F || lean != 0.0F ? worked() : held;
}

[[gnu::always_inline]] inline auto material_came::operator()(const Surface_state held) const -> Surface_state {
    const auto leaded = [&]() __attribute__((always_inline)) {
        const float core = 0.5F * heart;
        const Dual<2> beside = core - held.edge;
        const Dual<2> crossing = blob > 0.0F ? length(core - held.corner.across.field(), core - held.corner.along.field()) : Dual<2>(INFINITY);
        const Dual<2> blob_edge = crossing - blob;
        const Dual<2> soldered = blob > 0.0F ? shape_coverage(blob_edge) * held.corner.visibility : Dual<2>();
        const Dual<2> risen = blob > 0.0F && swell != 0.0F ? mound<2>(crossing, 0.6F * blob, held.site.footprint()) * (swell * held.corner.visibility) : Dual<2>();
        const bool strapped = mended > 0.0F && unit_draws(held.unit.own.element, seed, 1U).x < mended;
        const Dual<2> away = strapped ? min(beside, held.pieces.crack.distance.field()) : beside;
        const Dual<2> edge = away - 0.5F * width;

        const auto bulged = [&](const Surface_location& at) { return sag(at, branch(seed, 2U)); };
        const Dual<2> bulge = sag.active() ? bulged(held.site) : Dual<2>();
        const Surface_piece piece = sag.active() ? held.unit.piece(held.edge) : Surface_piece{};
        const auto leaned = [&]() -> Dual<2> {
            const float2 middle(piece.middle);
            const Dual<2> seat = bulged(held.site.shifted(held.site.dx * middle.x + held.site.dy * middle.y));
            return {seat.value - metal::dot(seat.slope, middle), seat.slope};
        };
        const Surface_state glass = held.raised(piece.shaped() ? leaned() : bulge);
        const Dual<2> brushed = smear > 0.0F ? shape_coverage(edge - smear) : Dual<2>();
        const Surface_state cemented = glass.replaced(cement.surface(held.surface), brushed, material_glass_constituent_filler).raised(brushed * fillet);

        const Dual<2> top = held.bed + crowned(fullness, true)(away * (2.0F / width)) * crown + risen + bulge;
        const Surface_state cast = held.with<&Surface_state::stock, &Surface_state::element, &Surface_state::part, &Surface_state::pieces>(held.site, 0U, 0U, Surface_pieces{});
        const Surface_state leaf = cast.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat, &Surface_state::constituent>(
            phase_mixed(metal.surface(), solder.surface(), soldered.value), top, top, soldered.value > 0.5F ? uint(material_glass_constituent_solder) : uint(material_glass_constituent_came));
        return covered(cemented, leaf, shape_coverage(min(edge, blob_edge))).with<&Surface_state::edge, &Surface_state::gap_depth>(held.edge, 0.0F);
    };
    return width > 0.0F && metal::isfinite(held.bed.value) ? by_reference(leaded) : held;
}

[[gnu::always_inline]] inline auto material_spacer::operator()(const Surface_state held) const -> Surface_state {
    const auto barred = [&]() __attribute__((always_inline)) {
        const Dual<2> from_bar = held.edge + inset;
        const Dual<2> under_bar = unit_coverage(from_bar) * unit_coverage(-(from_bar + width));
        const Dual<2> under_seal = unit_coverage(-from_bar) * unit_coverage(held.edge);
        const auto perforated = [&] {
            const auto& within = held.unit.within;
            const float2 left = float3(held.unit.half_extent).xy - metal::abs(within.point.xy);
            const Dual<2> along = plane_axis(within, left.x < left.y ? float2(0.0F, 1.0F) : float2(1.0F, 0.0F));
            return shape_coverage(length(from_bar + 0.5F * width, along - metal::rint(along.value / perforation) * perforation) - 0.5F * hole);
        };
        const Dual<2> breathing = perforation > 0.0F && hole > 0.0F ? perforated() : Dual<2>();
        return held.replaced(seal.surface(held.surface), under_seal, material_glass_constituent_seal)
            .replaced(phase_mixed(bar.surface(held.surface), beneath(held.surface, float3(0.0F)), breathing.value), under_bar, material_glass_constituent_spacer)
            .raised((under_bar + under_seal) * rise);
    };
    return width > 0.0F ? barred() : held;
}

#endif
