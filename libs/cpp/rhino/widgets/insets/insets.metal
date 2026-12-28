#include <metal_stdlib>

#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/numerics/bezier.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "inset_uniforms.hpp"
#include "rhino/widgets/primitives/surface_vertices.hpp"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[fragment]] auto rhino_widget_inset_fragment(const Surface_fragment sample [[stage_in]],
    const metal::texture2d<float> image [[texture(0)]],
    const metal::texture2d<float> annotations [[texture(1)]],
    constant rhino_widget_inset_uniforms& uniforms [[buffer(0)]],
    const device uint32_t* const outline [[buffer(1)]]) -> float4 {
    const float diameter = 2.0F * uniforms.radius;
    const float rim_width = uniforms.width + 2.0F * uniforms.spread;
    const auto inset_distance = [&] {
        const float2 step = float2(diameter) / float(metal::numeric_limits<short>::max());
        return Quadratic_arc::signed_distance(Steps<rhino_widget_inset_most_arcs>(uniforms.clip_count), sample.plane + uniforms.radius, rim_width + 1.0F, [&](const uint index) {
            const auto point = [&](const uint corner) { return float2(as_type<ushort2>(outline[3U * index + corner])) * step; };
            return Quadratic_arc{point(0U), point(1U), point(2U)};
        });
    };
    const float distance = uniforms.clip_count != 0U ? inset_distance() : metal::length(sample.plane) - uniforms.radius;
    const float edge = distance + 0.5F * rim_width;
    const float aa = metal::max(metal::fwidth(edge), 1.0F);
    const float fill = shape_coverage(edge, aa);
    const auto interior = [&] {
        constexpr metal::sampler linear(metal::filter::linear, metal::address::clamp_to_zero);
        constexpr metal::sampler nearest(metal::filter::nearest, metal::address::clamp_to_zero);
        constexpr metal_wrap_mode_code outside = metal_wrap_mode_code_black;
        const auto associated = [&](const metal::texture2d<float> texture, const float2 uv) {
            return bilinear(texture, uv * float2(texture_extent(texture)), outside, outside, float2(0.0F), [](const float4 color) { return premultiply(color); });
        };
        const float2 uv = uniforms.center + sample.plane * uniforms.texel;
        const bool point_sample = uniforms.nearest != 0U;
        const bool straight = uniforms.opaque == 0U && uniforms.associated_alpha == 0U;
        const float4 color = point_sample ? image.sample(nearest, uv) : straight ? associated(image, uv) : image.sample(linear, uv);
        const auto opaque = [&] {
            const float2 border = metal::saturate(metal::min(uv, 1.0F - uv) * float2(texture_extent(image)) + 0.5F);
            const float alpha = point_sample ? float(metal::all(uv >= 0.0F && uv < 1.0F)) : border.x * border.y;
            return float4(point_sample ? color.rgb * alpha : color.rgb, alpha);
        };
        const float4 picture = uniforms.opaque != 0U ? opaque() : straight && point_sample ? premultiply(color) : color;
        const float4 tinted = source_over(picture, uniforms.wash);
        const auto lettered = [&] {
            const float2 direction = float2(1.0F, uniforms.annotations == rhino_widget_inset_annotations_bottom_up ? -1.0F : 1.0F);
            return source_over(tinted, associated(annotations, 0.5F + sample.plane * direction / diameter));
        };
        return (uniforms.annotations != rhino_widget_inset_annotations_none ? lettered() : tinted) * fill;
    };
    const float4 frame = source_over(uniforms.halo * outline_coverage(edge, rim_width, aa), uniforms.rim * outline_coverage(edge, uniforms.width, aa));
    return uniforms.opacity * source_over(fill > 0.0F ? interior() : float4(0.0F), frame);
}
