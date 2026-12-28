#pragma once

#include "graphics/materials/layouts/unit_finish.h"
#include "graphics/materials/metals/alloys.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/detachment.h"
#include "graphics/materials/structure/solids.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "sheet.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/gaussian_field.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_glass_screen {
    packed_float2 pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between dots across and down, 0 for a whole face") USUAL(0.0F, 0.01F);
    packed_float2 diameter PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Diameter of a dot where the grade starts and where it ends") USUAL(0.0F, 0.01F);
    packed_float2 grade PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Places down from the top edge of the pane where the grade starts and ends, or down the sheet where no pane is laid");
    float stagger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift of every other row over the pitch");
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<Pattern_steps, 1> { return {{grid_steps(float2(pitch) * float2(1.0F, stagger > 0.0F ? 2.0F : 1.0F) * float(metal::all(float2(pitch) > 0.0F)))}}; }

    auto operator()(const Surface_state held) const -> Dual<2>;
#endif
} material_glass_screen;

typedef struct ROLE(finish, 0.2F) material_etching {
    material_glass_screen screen MEANING("Stencil the face is cut through");
    material_face face MEANING("Pits the acid or the grit leaves. At a roughness of 0 the body keeps its own");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the open stencil that is cut, 0 for a face left alone");
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between islands of a spattered resist, 0 without one") USUAL(0.0002F, 0.003F);
    float hurst PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Hurst exponent of the outline of an island, 1 for smooth bays, 0.4 for ragged ones and 4 for one size alone") USUAL(0.4F, 1.0F);
    float depth PARAMETER(parameter_unit_meter, -0.002F, 0.02F, "Matter taken off where it is cut. Below 0 the mold was cut, and its bite stands up on the part") USUAL(-0.0002F, 0.002F);
    float undercut PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Width of the wall around an island over that depth");
    uint32_t seed MEANING("Draw of the resist");
    STAGE
} material_etching;

typedef struct ROLE(finish, 0.2F) material_glass_film {
    material_glass_screen screen MEANING("Mask the film is laid through");
    material_detachment loss MEANING("How it comes away");
    float ior PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Refractive index of the film, 0 for none") USUAL(1.35F, 2.6F);
    float thickness PARAMETER(parameter_unit_micrometer, 0.0F, 10.0F, "Thickness of the film") USUAL(0.05F, 1.0F);
    float drift PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Spread of the logarithm of its thickness between places") USUAL(0.0F, 0.4F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between thick places and thin ones") USUAL(0.005F, 0.3F);
    uint32_t seed MEANING("Draw of the film");
    STAGE
} material_glass_film;

typedef struct ROLE(finish, 0.5F) material_glass_enamel {
    material_glass_screen screen MEANING("Screen the enamel is printed through");
    material_detachment loss MEANING("How it comes away");
    float halo PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the spoiled rim around a loss") USUAL(0.0F, 0.01F);
    packed_float3 color COLOR("Color of the fired enamel, linear Rec.709");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light it stops, 0 for none");
    packed_float3 spoiled COLOR("The same once air and water reached it");
    float spoiled_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Its roughness then");
    packed_float3 backing COLOR("Color behind it, seen where it came away");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the sound enamel");
    float thickness PARAMETER(parameter_unit_micrometer, 0.0F, 1000.0F, "Thickness of the enamel") USUAL(10.0F, 60.0F);
    float depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth over the thickness of the glass, 0 on the near face and 1 on the far one");
    STAGE
} material_glass_enamel;

typedef struct ROLE(finish, 0.5F) material_silvering {
    metal_conductor metal MEANING("Metal on the far face, silver or aluminum today and an amalgam of tin before 1840");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light the metal stops, below 1 for a two-way mirror and 0 for none");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the metal against the glass") USUAL(0.0F, 0.05F);
    material_tarnish tarnish MEANING("Sulfide that grows from the paint side where damp and air reach the metal, at its full thickness beside a loss");
    float veil PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that thickness grown over metal no loss has reached") USUAL(0.0F, 0.5F);
    material_detachment loss MEANING("Where damp gets behind the glass and the metal lets go");
    float halo PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the stained rim around a loss") USUAL(0.0F, 0.01F);
    packed_float3 paint COLOR("Paint behind the metal, seen where it came away and from the back");
    float paint_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of that paint");
    uint32_t side PARAMETER(parameter_unit_one, 0, 1, "Side in view: the metal through the glass at 0, the paint behind it at 1");
    STAGE
} material_silvering;

typedef struct ROLE(finish, 0.1F) material_glass_edge {
    material_bevel bevel MEANING("Arris or bevel cut on the edge, and the shells broken from it");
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

[[gnu::always_inline]] inline auto material_glass_film::operator()(const Surface_state held) const -> Surface_state {
    const auto laid = [&] {
        const float varied = uneven(held.stock.point, reach, brownian, drift, held.stock.footprint(), seed);
        const auto filmed = with<&metal_surface_properties::film_weight, &metal_surface_properties::film_thickness, &metal_surface_properties::film_ior>(held.surface, 1.0F, thickness * varied, ior);
        return held.replaced(filmed, screen(held) * (1.0F - loss.lost(held).share), held.constituent);
    };
    return ior >= 1.0F && thickness > 0.0F ? laid() : held;
}

[[gnu::always_inline]] inline auto material_glass_enamel::operator()(const Surface_state held) const -> Surface_state {
    const auto printed = [&] {
        constexpr float micrometer = 1.0e-6F;
        const auto& host = held.surface;
        const Dual<2> area = screen(held);
        const Layer_loss lost = loss.lost(held);
        const float gone = lost.share.value;
        const float bitten = lost.beside(halo).value;
        const auto sound = with<&metal_surface_properties::roughness, &metal_surface_properties::fluorescence>(
            beneath(host, metal::mix(float3(color), float3(spoiled), bitten)), metal::mix(roughness, spoiled_roughness, bitten), host.fluorescence * float4(float3(1.0F), depth));
        const auto fired = phase_mixed(sound, beneath(host, float3(backing)), gone);
        return behind_glass(held, depth, fired, area * opacity, gone > 0.5F ? material_glass_constituent_backing : material_glass_constituent_coating)
            .with<&Surface_state::oxide>(metal::max(held.oxide, bitten * area.value))
            .raised(area * (1.0F - lost.share) * (thickness * micrometer * (1.0F - depth)));
    };
    return opacity > 0.0F ? printed() : held;
}

[[gnu::always_inline]] inline auto material_silvering::operator()(const Surface_state held) const -> Surface_state {
    const auto painted = [&] { return with<&metal_surface_properties::roughness>(beneath(held.surface, float3(paint)), paint_roughness); };
    const auto silvered = [&] {
        const Layer_loss lost = loss.lost(held);
        const float gone = lost.share.value;
        const float bitten = lost.beside(halo).value;
        const auto bright = with<&metal_surface_properties::conductor, &metal_surface_properties::edge, &metal_surface_properties::roughness>(
            beneath(held.surface, float3(1.0F)), float4(float3(metal.reflectance), 1.0F), metal.edge, roughness);
        const auto sulfide = with<&material_tarnish::thickness>(tarnish, tarnish.thickness * metal::mix(veil, 1.0F, bitten));
        const auto metallic = sulfide.over(held.with<&Surface_state::surface>(bright), 0.0F).surface;
        return behind_glass(held, 1.0F, phase_mixed(metallic, painted(), gone), share, gone > 0.5F ? material_glass_constituent_backing : material_glass_constituent_coating)
            .with<&Surface_state::oxide>(metal::max(held.oxide, bitten));
    };
    return share <= 0.0F ? held : side > 0U ? held.replaced(painted(), share, material_glass_constituent_backing) : silvered();
}

// --- [EDGES]

[[gnu::always_inline]] inline auto material_glass_edge::operator()(const Surface_state held) const -> Surface_state {
    const auto worked = [&] {
        const Surface_state cut = held >> bevel;
        const float width = bevel.section.width;
        const float ground = width > 0.0F ? unit_coverage(cut.edge).value * unit_coverage(-(cut.edge + width)).value * (1.0F - cut.wear) : 0.0F;
        const Surface_wall wall = Surface_wall{max(-cut.edge, 0.0F), lean, roughness}.nearer(cut.pieces.through.wall);
        return cut.with<&Surface_state::surface, &Surface_state::pieces>(phase_mixed(cut.surface, with<&metal_surface_properties::roughness>(cut.surface, roughness), ground),
            with<&Surface_pieces::through>(cut.pieces, with<&Surface_piece::wall>(cut.pieces.through, wall)));
    };
    return bevel.section.width > 0.0F || bevel.section.chips.share > 0.0F || roughness > 0.0F || lean != 0.0F ? worked() : held;
}

#endif
