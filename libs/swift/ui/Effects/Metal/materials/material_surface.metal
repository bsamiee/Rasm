#include <metal_stdlib>

#include "effect.h"
#include "materials/material_field.h"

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
            const float3 normal = height_normal(slope, float2(metal::length(place.dx), metal::length(place.dy)));
            const float variance = metal::min(0.5F, 0.2F * metal::length_squared(metal::fwidth(normal)));
            const float3 lit = pattern_color(pattern, surface, normal, variance, field, straight);
            const float4 finish = premultiply(float4(lit, straight.a * surface.color.a));
            return at.shown(metal::mix(premultiply(straight), finish, field.finish.opacity));
        };
        return metal::quad_any(straight.a > 0.0F) ? finished() : at.color;
    }
};

// --- [COMPOSITION] ---------------------------------------------------------------------

template [[host_name("paper")]] [[stitchable]] decltype(color_effect<Material_view<Paper>>) color_effect<Material_view<Paper>>;
template [[host_name("timber")]] [[stitchable]] decltype(color_effect<Material_view<Timber>>) color_effect<Material_view<Timber>>;
template [[host_name("stone")]] [[stitchable]] decltype(color_effect<Material_view<Stone>>) color_effect<Material_view<Stone>>;
template [[host_name("concrete")]] [[stitchable]] decltype(color_effect<Material_view<Concrete>>) color_effect<Material_view<Concrete>>;
template [[host_name("masonry_running")]] [[stitchable]] decltype(color_effect<Material_view<Masonry<Bond::running>>>) color_effect<Material_view<Masonry<Bond::running>>>;
template [[host_name("masonry_flemish")]] [[stitchable]] decltype(color_effect<Material_view<Masonry<Bond::flemish>>>) color_effect<Material_view<Masonry<Bond::flemish>>>;
template [[host_name("masonry_herringbone")]] [[stitchable]] decltype(color_effect<Material_view<Masonry<Bond::herringbone>>>) color_effect<Material_view<Masonry<Bond::herringbone>>>;
template [[host_name("masonry_patterned")]] [[stitchable]] decltype(color_effect<Material_view<Masonry<Bond::patterned>>>) color_effect<Material_view<Masonry<Bond::patterned>>>;
template [[host_name("fabric")]] [[stitchable]] decltype(color_effect<Material_view<Fabric>>) color_effect<Material_view<Fabric>>;
template [[host_name("liquid_metal")]] [[stitchable]] decltype(color_effect<Material_view<Liquid_metal>>) color_effect<Material_view<Liquid_metal>>;
template [[host_name("metal_flake")]] [[stitchable]] decltype(color_effect<Material_view<Metal_flake>>) color_effect<Material_view<Metal_flake>>;
template [[host_name("ceramic")]] [[stitchable]] decltype(color_effect<Material_view<Ceramic>>) color_effect<Material_view<Ceramic>>;
template [[host_name("terrazzo")]] [[stitchable]] decltype(color_effect<Material_view<Terrazzo>>) color_effect<Material_view<Terrazzo>>;
template [[host_name("machined_linear")]] [[stitchable]] decltype(color_effect<Material_view<Machined<Machining::linear>>>) color_effect<Material_view<Machined<Machining::linear>>>;
template [[host_name("machined_circular")]] [[stitchable]] decltype(color_effect<Material_view<Machined<Machining::circular>>>) color_effect<Material_view<Machined<Machining::circular>>>;
template [[host_name("machined_crossed")]] [[stitchable]] decltype(color_effect<Material_view<Machined<Machining::crossed>>>) color_effect<Material_view<Machined<Machining::crossed>>>;
template [[host_name("lit")]] [[stitchable]] decltype(color_effect<Material_view<Lit>>) color_effect<Material_view<Lit>>;
template [[host_name("thin_film")]] [[stitchable]] decltype(color_effect<Material_view<Thin_film>>) color_effect<Material_view<Thin_film>>;
