#include <metal_stdlib>

#include "effect.h"
#include "materials/material_field.h"

#pragma METAL fp math_mode(relaxed)

// --- [MODELS] --------------------------------------------------------------------------

template <typename Pattern>
struct Material_view {
    Pattern pattern;

    auto operator()(const Site at) const -> half4 {
        const float4 straight = unpremultiply(at.linear(at.color));
        const float2 dx = metal::dfdx(at.position);
        const float2 dy = metal::dfdy(at.position);
        const auto finished = [&] {
            const Material_field field{pattern.record.finish, at.payload};
            const float scale = field.finish.scale;
            const Surface_location place{float3((at.position - at.bounds.xy) * scale, 0.0F) + field.finish.origin.xyz, float3(dx * scale, 0.0F), float3(dy * scale, 0.0F)};
            const Surface_material surface = pattern(field, place, straight);
            const float2 slope = float2(metal::dfdx(surface.height), metal::dfdy(surface.height));
            const float2 span = float2(metal::fast::length(place.dx), metal::fast::length(place.dy));
            const float3 normal = height_normal(slope, span);
            const float variance = metal::length_squared(slope / metal::max(span, 1e-6F));
            const float3 lit = pattern_color(pattern, surface, normal, variance, field, straight);
            const float4 finish = premultiply(float4(lit, straight.a * surface.color.a));
            return at.shown(metal::mix(premultiply(straight), finish, field.finish.opacity));
        };
        return metal::quad_any(straight.a > 0.0F) ? finished() : at.color;
    }
};

// --- [COMPOSITION] ---------------------------------------------------------------------

INSTANTIATE_EFFECT("paper", color_effect, Material_view<Paper>);
INSTANTIATE_EFFECT("timber", color_effect, Material_view<Timber>);
INSTANTIATE_EFFECT("stone", color_effect, Material_view<Stone>);
INSTANTIATE_EFFECT("concrete", color_effect, Material_view<Concrete>);
INSTANTIATE_EFFECT("masonry_running", color_effect, Material_view<Masonry<Bond::running>>);
INSTANTIATE_EFFECT("masonry_flemish", color_effect, Material_view<Masonry<Bond::flemish>>);
INSTANTIATE_EFFECT("masonry_herringbone", color_effect, Material_view<Masonry<Bond::herringbone>>);
INSTANTIATE_EFFECT("masonry_patterned", color_effect, Material_view<Masonry<Bond::patterned>>);
INSTANTIATE_EFFECT("fabric", color_effect, Material_view<Fabric>);
INSTANTIATE_EFFECT("liquid_metal", color_effect, Material_view<Liquid_metal>);
INSTANTIATE_EFFECT("metal_flake", color_effect, Material_view<Metal_flake>);
INSTANTIATE_EFFECT("ceramic", color_effect, Material_view<Ceramic>);
INSTANTIATE_EFFECT("terrazzo", color_effect, Material_view<Terrazzo>);
INSTANTIATE_EFFECT("machined_linear", color_effect, Material_view<Machined<Machining::linear>>);
INSTANTIATE_EFFECT("machined_circular", color_effect, Material_view<Machined<Machining::circular>>);
INSTANTIATE_EFFECT("machined_crossed", color_effect, Material_view<Machined<Machining::crossed>>);
INSTANTIATE_EFFECT("lit", color_effect, Material_view<Lit>);
INSTANTIATE_EFFECT("thin_film", color_effect, Material_view<Thin_film>);
