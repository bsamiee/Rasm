#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/primitives.h"

#include "lens.h"

#ifdef __METAL_VERSION__
#include "graphics/imaging/color/step_arguments.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(tone) imaging_vignette {
    shading_texture_table color MEANING("Color the darkening goes toward, in one texel. A texture where a shape is given");
    field_program shape MEANING("Shape that keeps its light while all around it darkens, none for the whole picture");
    imaging_lens lens MEANING("Lens that lets less light through toward its edge. One whose projection has no width covers any picture, through the window beside it");
    float falloff PARAMETER(parameter_unit_pixel, 0.0F, __FLT_MAX__, "Pixels over which the edge of the shape fades");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the color the darkening reaches");
    float strength PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Factor on the squared slope of a ray through the lens, 1 as in nature") USUAL(0.0F, 4.0F);
    float highlights PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the brightest light that keeps its level");
    packed_float2 window LANES("across", "down") PARAMETER(parameter_unit_one,
        0.0F,
        100.0F,
        "Slope of a ray to a corner of a picture the lens covers whatever its size, by its sides, as half the diagonal of the film over the focal length. 0 counts as 1") USUAL(0.1F, 2.0F);
    packed_float2 center LANES("right", "up") PARAMETER(parameter_unit_one, -10.0F, 10.0F, "Middle of that picture from the axis of the lens, in shares of its sides, as with a shifted lens")
        USUAL(-0.5F, 0.5F);
} imaging_vignette;

static_assert(sizeof(imaging_vignette) == 448U && alignof(imaging_vignette) == 8U && __builtin_offsetof(imaging_vignette, lens) == 16U && __builtin_offsetof(imaging_vignette, falloff) == 412U
              && __builtin_offsetof(imaging_vignette, window) == 428U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto vignette_applied(const float4 color, const Step_site site, const imaging_vignette vignette, const Step_payload payload) -> float4 {
    const auto fitted = [&]() __attribute__((always_inline)) {
        const float2 stated = vignette.window;
        const float2 window = metal::select(float2(1.0F), stated, stated > 0.0F) * site.extent / (0.5F * metal::length(site.extent));
        imaging_lens held = vignette.lens;
        held.projection.width = uint(site.extent.x);
        held.projection.height = uint(site.extent.y);
        held.projection.size = window;
        held.projection.center = float2(vignette.center) * window;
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
