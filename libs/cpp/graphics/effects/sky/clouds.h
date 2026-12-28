#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/imaging/color/program.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/textures.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

typedef struct cloud_paint {
    metal_table_texture colors MEANING("Color and opacity, straight, from the lowest tone to the highest. None keeps the light the matter scatters");
    metal_table_texture glow MEANING("Light by opacity in place of the color, none to keep the color");
    packed_float3 extinction PARAMETER(
        parameter_unit_one, -1.0F, INFINITY, "Optical depth of full density in red, green and blue, through a flat cloud or across the edge of a deep one. Below 0 takes density as opacity")
        USUAL(0.5F, 8.0F);
    float absorbed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light behind it the matter takes, 0 for matter that only shines");
    packed_float3 toward MEANING("Step toward the light over which shade is read, in the lengths of the cloud, up along y. 0 follows the sun over one billow");
    float shadow PARAMETER(parameter_unit_stop, -16.0F, 16.0F, "Light a place loses where the step toward the light runs into full density") USUAL(0.0F, 4.0F);
    float lit PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the tone that follows the side turned to the light. The rest follows density");
    float risen PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the tone that follows height from base to top");
    float level PARAMETER(parameter_unit_stop, -32.0F, 32.0F, "Light of the ramps over their stated colors") USUAL(-4.0F, 16.0F);
    float forward PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Light added around the sun, over the light an even spread sends to the eye") USUAL(0.0F, 4.0F);
    float lean PARAMETER(parameter_unit_one, -0.99F, 0.99F, "How closely that light gathers around the sun") USUAL(0.5F, 0.9F);
    float air PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the air in front drawn over the matter. 0 keeps every color as it is painted");
    float start PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance from the eye at which the matter starts to show");
    float cutoff PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance from the eye beyond which it is left out. Infinite for none");
} cloud_paint;

static_assert(sizeof(cloud_paint) == 80U && alignof(cloud_paint) == 8U);
static_assert(__builtin_offsetof(cloud_paint, extinction) == 16U && __builtin_offsetof(cloud_paint, toward) == 32U && __builtin_offsetof(cloud_paint, start) == 72U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__
struct Painted {
    float3 light;
    float held;
    float3 extinction;

    auto depth() const -> float3 { return metal::select(metal::max(extinction, 0.0F) * held, float3(-metal::log(metal::max(1.0F - held, FLT_MIN))), extinction < 0.0F); }

    auto opacity() const -> float3 { return metal::select(shading::removed_share(metal::max(extinction, 0.0F) * held), float3(held), extinction < 0.0F); }

    auto medium(const float across, const float absorbed) const -> shading::Medium {
        const float3 rate = depth() / across;
        return {absorbed * rate, float3(0.0F), light * rate};
    }
};

struct Tone {
    float density;
    float shaded = 0.0F;
    float height = 0.5F;
    float cosine = 0.0F;

    template <typename Table>
    [[gnu::always_inline]] auto painted(const cloud_paint paint, const Table colors, const Table glow, const float covered = 1.0F) const -> Painted {
        const float place = metal::mix(metal::mix(density, 0.5F - 0.5F * metal::clamp(shaded, -1.0F, 1.0F), paint.lit), height, paint.risen);
        const float4 ink = ramp_sample(colors, 0U, colors.get_width(), 0.0F, place);
        const float held = covered * ink.a;
        const auto shone = [&] {
            const float3 light = table_missing(glow) ? ink.rgb : ramp_sample(glow, 0U, glow.get_width(), 0.0F, ink.a).rgb;
            const float around = paint.forward > 0.0F ? metal::fma(paint.forward, shading::draine(cosine, {paint.lean, 0.0F}) / shading::isotropic_phase, 1.0F) : 1.0F;
            return light * (around * metal::exp2(paint.level - paint.shadow * shaded));
        };
        return {held > 0.0F ? shone() : float3(0.0F), held, float3(paint.extinction)};
    }
};
#endif
