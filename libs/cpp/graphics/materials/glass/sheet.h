#pragma once

#include "decoration.h"
#include "edge.h"
#include "fluorescence.h"
#include "forming.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/materials/structure/solids.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "mirror.h"
#include "temper.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/guides.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_glass_plies = 3 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.2F) material_wires {
    packed_float3 color REFLECTANCE("Reflectance of the metal head-on, linear Rec.709");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the metal");
    packed_float2 spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between wires across and down, 0 for none") USUAL(0.0F, 0.025F);
    float diameter PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Diameter of a wire") USUAL(0.0004F, 0.001F);
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the mesh in the sheet");
    float anisotropy PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Stretch of a highlight across the round of a wire");
    float depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth of the mesh over the thickness");
    float stray PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Standard deviation of the distance the rollers dragged a wire from its line");
    uint32_t seed MEANING("Draw of the mesh");
    STAGE
} material_wires;

typedef struct material_glass_ply {
    material_constituent medium MEANING("Glass, interlayer or color of the ply");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Thickness of the ply, 0 for none") USUAL(0.0002F, 0.012F);
} material_glass_ply;

typedef struct ROLE(substance, 0.5F) material_glass {
    material_solid sheet MEANING("Near ply: its melt, what hangs in it, its cracks and both faces of the pane");
    material_glass_ply plies MEANING(
        "Plies behind it in turn, as an interlayer and a second pane, or clear glass under a flash of color. Clear plies in front of a cloudy one color what it sends back")[material_glass_plies];
    material_glass_spin spin;
    material_glass_draw draw;
    material_glass_roller roller;
    material_glass_trails trails MEANING("Threads and drops laid on the near face");
    material_face mold MEANING("Form the sheet sagged into in the kiln, which bends both faces alike");
    material_wires wires;
    material_fluorescence fluorescence MEANING("Ions in the melt that glow under a lamp");
    material_glass_edge edge;
    material_temper temper;
    material_etching frosting;
    material_glass_film film;
    material_glass_enamel enamel;
    material_silvering silvering;
    uint32_t side PARAMETER(parameter_unit_one, 0, 1, "Face in view: the near one at 0, the far one at 1");
    uint32_t pane PARAMETER(parameter_unit_one, 0, 1, "A body whose far face the model holds at 0, a pane modelled as one face seen from both sides at 1");
#ifdef __METAL_VERSION__
    auto stacked() const -> struct Glass_stack;
    auto molten(const Surface_location at, const struct Glass_stack stack) const -> material_solid;
#endif
    STAGE
} material_glass;

#ifdef __METAL_VERSION__

struct Glass_stack {
    float3 absorbed MEANING("Light absorbed on one way through the body") = 0.0F;
    float3 scattered = 0.0F;
    float forward = 0.0F;
    float2 bent MEANING("Index and dispersion, each by the thickness that has it") = 0.0F;
    float thickness = 0.0F;
    float clouded MEANING("Turns light has lost its way by on one way through the body") = 0.0F;
    float3 tint MEANING("Light absorbed on one way through the clear plies in front of it") = 0.0F;
    float front MEANING("Thickness of those plies") = 0.0F;

    auto medium(const material_constituent otherwise) const -> material_constituent {
        const float inverse = safe_div(1.0F, thickness);
        const float turned = metal::dot(scattered, float3(1.0F / 3.0F));
        const auto stacked = [&] {
            const auto body = otherwise.attenuating(absorbed * inverse, scattered * inverse, safe_div(forward, turned));
            return with<&material_constituent::ior, &material_constituent::dispersion>(body, bent.x * inverse, bent.y * inverse);
        };
        return thickness > 0.0F ? stacked() : otherwise;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REINFORCEMENT]

[[gnu::always_inline]] inline auto material_wires::operator()(const Surface_state held) const -> Surface_state {
    const auto meshed = [&] {
        const float2 mesh(spacing);
        const Dual<2> bent = material_roughness{.amplitude = stray, .wavelength = 4.0F * metal::max(mesh.x, mesh.y), .hurst = 2.0F, .ductility = 1.0F}(held.stock, seed);
        const Strand_guide axes = straight_guide(held.stock, turn);
        const Dual<2> upright = mesh.x > 0.0F ? periodic_coverage(axes.along + bent, mesh.x, diameter) : Dual<2>();
        const Dual<2> level = mesh.y > 0.0F ? periodic_coverage(axes.across + bent, mesh.y, diameter) : Dual<2>();
        const Dual<2> covered = upright + level - upright * level;
        const float2 stretched = slope_moment(anisotropy, turn) * safe_div(upright.value - level.value, covered.value);
        const auto wire = with<&metal_surface_properties::anisotropy>(metallic_beneath(held.surface, float3(color), roughness, depth), stretched);
        return held.replaced(wire, covered, material_glass_constituent_wire);
    };
    return diameter > 0.0F && metal::any(float2(spacing) > 0.0F) ? meshed() : held;
}

// --- [MELT]

inline auto material_glass::stacked() const -> Glass_stack {
    constexpr uint count = material_glass_plies + 1U;
    constexpr float cloudy = 0.25F;
    return fold(Steps<count>(), Glass_stack{}, [&](const uint index, const Glass_stack held) {
        const uint place = side > 0U ? count - 1U - index : index;
        const material_constituent medium = (place > 0U ? plies[place - 1U].medium : sheet.matrix).solved();
        const float depth = place > 0U ? plies[place - 1U].thickness : sheet.thickness;
        const float3 turned = depth * float3(medium.scattering);
        const float mean = metal::dot(turned, float3(1.0F / 3.0F));
        const float clouded = (1.0F - medium.asymmetry) * mean;
        const bool covered = clouded >= cloudy && held.clouded < cloudy;
        const Glass_stack below = covered ? Glass_stack{.tint = held.absorbed, .front = held.thickness} : held;
        return Glass_stack{
            below.absorbed + depth * float3(medium.absorption),
            below.scattered + turned,
            below.forward + medium.asymmetry * mean,
            below.bent + depth * float2(medium.ior, medium.dispersion),
            below.thickness + depth,
            below.clouded + clouded,
            below.tint,
            below.front
        };
    });
}

[[gnu::always_inline]] inline auto material_glass::molten(const Surface_location at, const Glass_stack stack) const -> material_solid {
    material_solid body = with<&material_solid::matrix, &material_solid::thickness>(sheet, stack.medium(sheet.matrix), stack.thickness);
    const float stretched = spin.radius > 0.0F ? math_tau * spin.guide(at).along.value + M_PI_2_F : draw.direction;
    each(Steps<material_solid_inclusions>(), [&](const uint index) { body.inclusions[index].direction += stretched; });
    each(Steps<2U>(side > 0U ? 2U : 0U), [&](const uint index) {
        const material_face opposite = sheet.faces[1U - index];
        body.faces[index] = opposite;
    });
    return body;
}

// --- [PANE]

[[gnu::always_inline]] inline auto material_glass::operator()(const Surface_state held) const -> Surface_state {
    const bool turned = side > 0U;
    const Glass_stack stack = stacked();
    const material_solid body = molten(held.stock, stack);
    const auto placed = [&](const float depth) { return turned ? 1.0F - depth : depth; };
    const auto formed = [&](const Surface_state at) {
        const Dual<2> figure = roller(at.stock, at.period) + spin(at.stock) + draw(at.stock, at.period) + trails(at.stock, at.period);
        const Surface_state made = body.formed(at, turned ? Dual<2>() : figure);
        const auto thickened = [&] { return material_constituent::of(made.surface).filling(made.surface, metal::max(made.surface.thickness + figure.value, 0.0F)); };
        const auto shown = turned && figure.value != 0.0F ? thickened() : made.surface;
        const auto cased = stack.front > 0.0F ? overlaid(shown, metal::exp(-2.0F * stack.tint), shown.ior, body.faces[0].roughness, 0.0F) : shown;
        const Surface_state melt = made.with<&Surface_state::surface>(cased) >> with<&material_wires::depth>(wires, placed(wires.depth));
        return melt.raised(mold(at.stock, branch(mold.seed, 1U)));
    };
    const Surface_state made = body.cleaved(held, formed) >> fluorescence >> edge >> temper >> frosting >> film >> with<&material_glass_enamel::depth>(enamel, placed(enamel.depth));
    const Surface_state backed = turned ? silvering.painted(made) : silvering.laid(made, held.height - (stack.thickness + stack.front));
    return pane > 0U ? backed.with<&Surface_state::surface>(sheeted(backed.surface)) : backed;
}

#endif
