#pragma once

#include "graphics/imaging/color/step_arguments.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "lens.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(tone) imaging_vignette {
    metal_table_texture color MEANING("Color the darkening goes toward, in one texel. A texture where a shape is given");
    metal_field_program_parameters shape MEANING("Shape that keeps its light while all around it darkens, none for the whole picture");
    Lens lens MEANING("Lens that lets less light through toward its edge. One whose projection has no width covers any picture. Its size then scales the sides of that picture, taken in half "
                      "diagonals, and its center is in shares of them");
    float falloff MEANING("Pixels over which the edge of the shape fades");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the color the darkening reaches");
    float strength PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Factor on the squared slope of a ray through the lens, 1 as in nature") USUAL(0.0F, 4.0F);
    float highlights PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the brightest light that keeps its level");
} imaging_vignette;

static_assert(sizeof(imaging_vignette) == 432U && alignof(imaging_vignette) == 8U && __builtin_offsetof(imaging_vignette, lens) == 16U && __builtin_offsetof(imaging_vignette, falloff) == 412U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
[[gnu::always_inline]] inline auto vignette_applied(const float4 color, const Step_site site, const imaging_vignette vignette, const Step_payload payload) -> float4 {
    const auto fitted = [&] {
        const float2 window = float2(vignette.lens.projection.size) * site.extent / (0.5F * metal::length(site.extent));
        Lens held = vignette.lens;
        held.projection.width = uint(site.extent.x);
        held.projection.height = uint(site.extent.y);
        held.projection.size = window;
        held.projection.center = float2(vignette.lens.projection.center) * window;
        return held;
    };
    const auto shaped = [&] { return shape_coverage(Shape_program{payload.first, vignette.shape}(site.point.x, site.point.y), 0.0F, vignette.falloff); };
    const auto darkened = [&] {
        const float light = (vignette.shape.count > 0U ? shaped() : 1.0F) * lens_illumination(vignette.lens.projection.width == 0U ? fitted() : vignette.lens, site.point, vignette.strength);
        const float peak = metal::max3(color.r, color.g, color.b);
        const float kept = vignette.highlights > 0.0F && color.a > 0.0F ? vignette.highlights * metal::smoothstep(0.0F, color.a, peak) : 0.0F;
        const float3 toward = payload.texels(vignette.color).read(uint2(0U)).rgb;
        return float4(metal::mix(color.rgb, toward * color.a, metal::saturate(vignette.opacity * (1.0F - light) * (1.0F - kept))), color.a);
    };
    return vignette.opacity > 0.0F ? darkened() : color;
}
#endif
