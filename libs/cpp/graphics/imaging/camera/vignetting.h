#pragma once

#include "graphics/imaging/color/step_arguments.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "lens.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(tone) Lens_vignette {
    metal_table_texture color;
    Lens lens MEANING("Lens that lets less light through toward its edge. One whose projection has no width covers any picture. Its size then scales the sides of that picture, taken in half "
                      "diagonals, and its center is in shares of them");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the color the darkening reaches");
    float strength MEANING("Factor on the squared slope of a ray, 1 as in nature");
    float highlights PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the brightest light that keeps its level");
} Lens_vignette;

typedef struct SUBJECT(tone) Shape_vignette {
    metal_table_texture color;
    metal_field_program_parameters program;
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the color the darkening reaches");
    float falloff MEANING("Pixels over which the edge of the shape fades");
    float highlights PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the brightest light that keeps its level");
    uint32_t reserved;
} Shape_vignette;

static_assert(sizeof(Lens_vignette) == 264U && alignof(Lens_vignette) == 8U);
static_assert(sizeof(Shape_vignette) == 32U && alignof(Shape_vignette) == 8U);
static_assert(__builtin_offsetof(Lens_vignette, lens) == 8U && __builtin_offsetof(Lens_vignette, opacity) == 248U);
static_assert(__builtin_offsetof(Shape_vignette, program) == 8U && __builtin_offsetof(Shape_vignette, opacity) == 16U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto vignetted(const float4 color, const float3 toward, const float amount, const float highlights) -> float4 {
    const float peak = metal::max3(color.r, color.g, color.b);
    const float kept = highlights > 0.0F && color.a > 0.0F ? highlights * metal::smoothstep(0.0F, color.a, peak) : 0.0F;
    return float4(metal::mix(color.rgb, toward * color.a, metal::saturate(amount * (1.0F - kept))), color.a);
}

static inline auto lens_over(const Lens lens, const float2 extent) -> Lens {
    const float2 window = float2(lens.projection.size) * extent / (0.5F * metal::length(extent));
    const auto fitted = [&] {
        Lens held = lens;
        held.projection.width = uint(extent.x);
        held.projection.height = uint(extent.y);
        held.projection.size = window;
        held.projection.center = float2(lens.projection.center) * window;
        return held;
    };
    return lens.projection.width == 0U ? fitted() : lens;
}

inline auto lens_vignette_applied(const float4 color, const Step_site site, const Lens_vignette vignette, const Step_payload payload) -> float4 {
    const auto darkened = [&] {
        const float light = lens_illumination(lens_over(vignette.lens, site.extent), site.point, vignette.strength);
        return vignetted(color, payload.texels(vignette.color).read(uint2(0U)).rgb, vignette.opacity * (1.0F - light), vignette.highlights);
    };
    return vignette.opacity > 0.0F ? darkened() : color;
}
#endif
