#pragma once

#include "graphics/imaging/camera/lens.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Lens_vignette {
    metal_table_texture color;
    Lens lens;
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the color the darkening reaches");
    float strength MEANING("Factor on the squared slope of a ray, 1 as in nature");
    float highlights PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the brightest light that keeps its level");
} Lens_vignette;

typedef struct Shape_vignette {
    metal_table_texture color;
    metal_field_program_parameters program;
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the color the darkening reaches");
    float falloff MEANING("Pixels over which the edge of the shape fades");
    float highlights PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the brightest light that keeps its level");
    uint32_t reserved;
} Shape_vignette;

static_assert(sizeof(Lens_vignette) == 168U && alignof(Lens_vignette) == 8U);
static_assert(sizeof(Shape_vignette) == 32U && alignof(Shape_vignette) == 8U);
static_assert(__builtin_offsetof(Lens_vignette, lens) == 8U && __builtin_offsetof(Lens_vignette, opacity) == 156U);
static_assert(__builtin_offsetof(Shape_vignette, program) == 8U && __builtin_offsetof(Shape_vignette, opacity) == 16U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto vignetted(const float4 color, const float3 toward, const float amount, const float highlights) -> float4 {
    const float peak = metal::max3(color.r, color.g, color.b);
    const float kept = highlights > 0.0F && color.a > 0.0F ? highlights * metal::smoothstep(0.0F, color.a, peak) : 0.0F;
    return float4(metal::mix(color.rgb, toward * color.a, metal::saturate(amount * (1.0F - kept))), color.a);
}

template <typename Table>
inline auto lens_vignette_from(const float4 color, const float2 point, const Lens_vignette vignette, const Table toward) -> float4 {
    const auto darkened = [&] { return vignetted(color, toward.read(uint2(0U)).rgb, vignette.opacity * (1.0F - lens_illumination(vignette.lens, point, vignette.strength)), vignette.highlights); };
    return vignette.opacity > 0.0F ? darkened() : color;
}
#endif
