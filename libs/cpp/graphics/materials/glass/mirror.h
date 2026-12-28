#pragma once

#include "graphics/materials/metals/alloys.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/detachment.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "forming.h"
#include "graphics/materials/structure/constituents.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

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
#ifdef __METAL_VERSION__
    auto laid(const Surface_state held, const Dual<2> far) const -> Surface_state;
    auto painted(const Surface_state held) const -> Surface_state;
#endif
    STAGE
} material_silvering;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_silvering::laid(const Surface_state held, const Dual<2> far) const -> Surface_state {
    const auto silvered = [&] {
        const auto& host = held.surface;
        const Layer_loss lost = loss.lost(held, Layer_hold{});
        const float gone = lost.share.value;
        const float bitten = lost.beside(halo).value;
        const float3 passed = material_constituent::of(host).transmitted(2.0F * host.thickness).rgb;
        const auto bright = with<&metal_surface_properties::conductor, &metal_surface_properties::edge, &metal_surface_properties::roughness>(
            beneath(host, float3(1.0F)), float4(float3(metal.reflectance), 1.0F), metal.edge, roughness);
        const auto sulfide = with<&material_tarnish::thickness>(tarnish, tarnish.thickness * metal::mix(veil, 1.0F, bitten));
        const auto metallic = sulfide.over(held.with<&Surface_state::surface>(bright), 0.0F, metal).surface;
        const auto exposed = with<&metal_surface_properties::roughness>(beneath(host, float3(paint)), paint_roughness);
        const auto seen = overlaid(phase_mixed(metallic, exposed, gone), passed, host.ior, host.roughness, 0.0F);
        return held.replaced(seen, share, gone > 0.5F ? material_glass_constituent_backing : material_glass_constituent_coating)
            .with<&Surface_state::oxide, &Surface_state::height>(metal::max(held.oxide, bitten), share > 0.5F ? far : held.height);
    };
    return share > 0.0F ? silvered() : held;
}

[[gnu::always_inline]] inline auto material_silvering::operator()(const Surface_state held) const -> Surface_state { return laid(held, held.height - held.surface.thickness); }

[[gnu::always_inline]] inline auto material_silvering::painted(const Surface_state held) const -> Surface_state {
    return share > 0.0F ? held.replaced(with<&metal_surface_properties::roughness>(beneath(held.surface, float3(paint)), paint_roughness), share, material_glass_constituent_backing) : held;
}

#endif
