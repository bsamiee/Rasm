#pragma once

#include "graphics/materials/layouts/unit_finish.h"
#include "graphics/materials/metals/alloys.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/detachment.h"
#include "graphics/materials/structure/solids.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "sheet.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/gaussian_field.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) material_glass_screen {
    packed_float2 pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between dots across and down, 0 for a whole face") USUAL(0.0F, 0.01F);
    packed_float2 diameter PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Diameter of a dot where the grade starts and where it ends") USUAL(0.0F, 0.01F);
    packed_float2 grade PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Places down from the top edge of the pane where the grade starts and ends, or down the sheet where no pane is laid");
    float stagger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift of every other row over the pitch");
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<Pattern_steps, 1> { return {{grid_steps(float2(pitch) * float2(1.0F, stagger > 0.0F ? 2.0F : 1.0F) * float(metal::all(float2(pitch) > 0.0F)))}}; }

    auto operator()(const Surface_state held) const -> Dual<2>;
#endif
} material_glass_screen;

typedef struct ROLE(finish, 0.2F) SUBJECT(relief) material_etching {
    material_glass_screen screen MEANING("Stencil the face is cut through");
    material_face face MEANING("Pits the acid or the grit leaves. At a roughness of 0 the body keeps its own");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the open stencil that is cut, 0 for a face left alone");
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between islands of a spattered resist, 0 without one") USUAL(0.0002F, 0.003F);
    float hurst PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Hurst exponent of the outline of an island, 1 for smooth bays, 0.4 for ragged ones and 4 for one size alone") USUAL(0.4F, 1.0F);
    float depth PARAMETER(parameter_unit_meter, -0.002F, 0.02F, "Matter taken off where it is cut. Below 0 the mold was cut, and its bite stands up on the part") USUAL(-0.0002F, 0.002F);
    float undercut PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Width of the wall around an island over that depth");
    uint32_t seed SEED("Draw of the resist");
    STAGE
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
    float thickness PARAMETER(parameter_unit_micrometer, 0.0F, 1000.0F, "Thickness of the body, which stands up on the near face") USUAL(10.0F, 60.0F);
    float film PARAMETER(parameter_unit_micrometer, 0.0F, 10.0F, "Thickness of a clear film that colors light by interference, 0 for none") USUAL(0.05F, 1.0F);
    float film_ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Refractive index of that film") USUAL(1.35F, 2.6F);
    float film_drift PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Spread of the logarithm of its thickness between places") USUAL(0.0F, 0.4F);
    float film_reach PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between thick places and thin ones") USUAL(0.005F, 0.3F);
    float depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Glass in front of the body over the thickness of the pane, 0 on the near face and 1 on the far one");
    uint32_t side PARAMETER(parameter_unit_one, 0, 1, "Side in view: the body through the glass at 0, the paint behind it at 1");
    uint32_t seed MEANING("Draw of the film");
    STAGE
} material_glass_coating;

typedef struct ROLE(finish, 0.1F) SUBJECT(light) material_glass_edge {
    material_bevel bevel MEANING("Arris or bevel cut on a free edge, past which no glass stands, and the shells broken from it");
    float lean PARAMETER(parameter_unit_radian, -1.2F, 1.2F, "Angle the edge leans from square, above 0 where its foot stands out past the face");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness the wheel left on the edge and its bevel, 0 once polished to mirror the scene") USUAL(0.0F, 0.6F);
    STAGE
} material_glass_edge;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COVERAGE]

[[gnu::always_inline]] inline auto material_glass_screen::operator()(const Surface_state held) const -> Dual<2> {
    const auto dotted = [&] {
        const Surface_location place = from_corner(held);
        const metal::float2x2 stated = metal::transpose(repeating(spacings()[0], held.period).stated);
        const Dual<2> across = plane_axis(place, stated[0]);
        const Dual<2> down = plane_axis(place, stated[1]);
        const Dual<2> breadth = mix(Dual<2>(diameter.x), diameter.y, saturate((down - grade.x) * safe_div(1.0F, grade.y - grade.x)));
        const Dual<2> center = fold(Steps<2U>(), Dual<2>(INFINITY), [&](const uint index, const Dual<2> nearest) {
            const float row = metal::floor(down.value / pitch.y - 0.5F) + float(index);
            const Dual<2> beside = across - pitch.x * (0.5F + stagger * (row - 2.0F * metal::floor(0.5F * row)));
            return min(nearest, length(beside - pitch.x * metal::rint(beside.value / pitch.x), down - pitch.y * (row + 0.5F)));
        });
        const Dual<2> mean = saturate(squared(breadth) * (M_PI_4_F / (pitch.x * pitch.y)));
        return breadth.value > 0.0F ? mix(mean, shape_coverage(center - breadth * 0.5F), frequency_clamp(held.site.footprint() / metal::min(pitch.x, pitch.y))) : Dual<2>();
    };
    return pitch.x > 0.0F && pitch.y > 0.0F ? dotted() : Dual<2>(1.0F);
}

// --- [FACES]

[[gnu::always_inline]] inline auto material_etching::operator()(const Surface_state held) const -> Surface_state {
    const auto bitten = [&] {
        const Dual<2> resist = rough(held.stock, pitch, hurst, seed);
        return patches(resist, share, metal::length(resist.slope) * safe_div(undercut * metal::abs(depth), held.stock.footprint()));
    };
    const auto cut = [&] {
        const Dual<2> open = screen(held) * (pitch > 0.0F ? bitten() : Dual<2>(share));
        const auto worked = with<&metal_surface_properties::roughness>(held.surface, face.roughness > 0.0F ? face.roughness : held.surface.roughness);
        return held.replaced(worked, open, held.constituent, held.pores).raised(open * (face(held.stock, face.seed) - depth));
    };
    return share > 0.0F ? cut() : held;
}

// --- [COATINGS]

[[gnu::always_inline]] inline auto material_glass_coating::operator()(const Surface_state held) const -> Surface_state {
    const auto coated = [&] {
        constexpr float micrometer = 1.0e-6F;
        const Dual<2> area = screen(held);
        const Layer_loss lost = loss.lost(held);
        const float gone = lost.share.value;
        const float bitten = lost.beside(halo).value;
        const auto matter = [&](const material_constituent made) {
            return with<&metal_surface_properties::fluorescence>(made.surface(beneath(held.surface, float3(1.0F))), held.surface.fluorescence * float4(float3(1.0F), depth));
        };
        const auto painted = [&] {
            const auto aged = spoiled.stated() ? phase_mixed(matter(body), matter(spoiled), bitten) : matter(body);
            const auto sulfide = with<&material_tarnish::thickness>(tarnish, tarnish.thickness * metal::mix(veil, 1.0F, bitten));
            const auto sound = body.metalness > 0.0F ? sulfide.over(held.with<&Surface_state::surface>(aged), 0.0F).surface : aged;
            return behind_glass(held, depth, phase_mixed(sound, matter(backing), gone), area * share, gone > 0.5F ? material_glass_constituent_backing : material_glass_constituent_coating)
                .with<&Surface_state::oxide>(metal::max(held.oxide, bitten * area.value))
                .raised(area * (1.0F - lost.share) * (thickness * micrometer * (1.0F - depth)));
        };
        const Surface_state laid = share <= 0.0F ? held : side > 0U ? held.replaced(matter(backing), area * share, material_glass_constituent_backing) : painted();
        const auto filmed = [&] {
            const float grown = film * uneven(held.stock.point, film_reach, brownian, film_drift, held.stock.footprint(), seed);
            const auto colored = with<&metal_surface_properties::film_weight, &metal_surface_properties::film_thickness, &metal_surface_properties::film_ior>(laid.surface, 1.0F, grown, film_ior);
            return laid.replaced(colored, area * (1.0F - lost.share), laid.constituent, laid.pores);
        };
        return film > 0.0F ? filmed() : laid;
    };
    return share > 0.0F || film > 0.0F ? coated() : held;
}

// --- [EDGES]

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

#endif
