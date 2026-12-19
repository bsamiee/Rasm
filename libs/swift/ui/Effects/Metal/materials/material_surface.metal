#include <metal_stdlib>

#include "effect.h"
#include "materials/finish_lighting.h"

// --- [MODELS] --------------------------------------------------------------------------

template <typename Pattern>
struct Material_view {
    Pattern pattern;

    auto operator()(const Site at) const -> half4 {
        const float4 straight = unpremultiply(at.linear(at.color));
        const auto finished = [&] {
            const Illuminated_field field{pattern.record.finish, at.payload};
            const float scale = field.finish.scale;
            const Surface_location place{
                float3((at.position - at.bounds.xy) * scale, 0.0F) + field.finish.origin.xyz, float3(metal::dfdx(at.position) * scale, 0.0F), float3(metal::dfdy(at.position) * scale, 0.0F)
            };
            const Surface_material surface = pattern(field.material(), place, straight);
            const float2 slope = field.finish.relief_strength * float2(metal::dfdx(surface.height), metal::dfdy(surface.height));
            const auto axes = surface_axes(place);
            const float4 relief = height_relief(height_gradient(place, axes, slope));
            const float3 lit = pattern_color(pattern, surface, relief, field, chart_moment(surface.orientation, axes));
            return straight.a > 0.0F ? at.shown(layered_material(straight, lit, surface.color.a, field.finish.opacity)) : at.color;
        };
        return metal::quad_any(straight.a > 0.0F) ? finished() : at.color;
    }
};

// --- [COMPOSITION] ---------------------------------------------------------------------

INSTANTIATE_EFFECT("paper", half4, Material_view<Paper>);
INSTANTIATE_EFFECT("timber", half4, Material_view<Timber>);
INSTANTIATE_EFFECT("stone", half4, Material_view<Stone>);
INSTANTIATE_EFFECT("concrete", half4, Material_view<Concrete>);
INSTANTIATE_EFFECT("masonry_running", half4, Material_view<Masonry<Bond::running>>);
INSTANTIATE_EFFECT("masonry_flemish", half4, Material_view<Masonry<Bond::flemish>>);
INSTANTIATE_EFFECT("masonry_herringbone", half4, Material_view<Masonry<Bond::herringbone>>);
INSTANTIATE_EFFECT("masonry_patterned", half4, Material_view<Masonry<Bond::patterned>>);
INSTANTIATE_EFFECT("fabric", half4, Material_view<Fabric>);
INSTANTIATE_EFFECT("liquid_metal", half4, Material_view<Liquid_metal>);
INSTANTIATE_EFFECT("metal_flake", half4, Material_view<Metal_flake>);
INSTANTIATE_EFFECT("ceramic", half4, Material_view<Ceramic>);
INSTANTIATE_EFFECT("terrazzo", half4, Material_view<Terrazzo>);
INSTANTIATE_EFFECT("machined_linear", half4, Material_view<Machined<Machining::linear>>);
INSTANTIATE_EFFECT("machined_circular", half4, Material_view<Machined<Machining::circular>>);
INSTANTIATE_EFFECT("machined_crossed", half4, Material_view<Machined<Machining::crossed>>);
INSTANTIATE_EFFECT("lit", half4, Material_view<Lit>);
INSTANTIATE_EFFECT("thin_film", half4, Material_view<Thin_film>);
