#pragma once

#include "graphics/imaging/camera/aperture.h"
#include "graphics/shading/parameter.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(light) effect_bokeh {
    metal_iris_parameters iris MEANING("Opening the light of what is out of focus spreads over. A circumradius of 0 leaves a plain disc");
    float fringe PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Difference in radius between red and blue") USUAL(-0.1F, 0.1F);
    float clipping PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the opening the barrel hides at the edge of the frame") USUAL(0.0F, 0.6F);
    float rim PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Light a bright rim adds") USUAL(0.0F, 1.0F);
    float rim_width PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the radius that rim takes") USUAL(0.1F, 0.4F);
#ifdef __METAL_VERSION__
    MEANING("Light of a disc of this radius at an offset from its middle, by channel, with what it covers. The place runs from -1 to 1 over the frame")
    [[gnu::always_inline]] auto operator()(const float2 offset, const float radius, const float ramp, const float2 place) const -> float4 {
        const float2 oblique = clipping * radius * place;
        const auto outlines = iris_outline(iris);
        const auto weights = iris_weights(iris, fringe);
        const auto opening = [&](const float size) {
            const float4 front = weights(outlines(offset), size, ramp);
            return clipping > 0.0F ? metal::min(front, weights(outlines(offset - oblique), size, ramp)) : front;
        };
        const float4 disc = opening(radius);
        const float4 bright = rim > 0.0F ? disc + rim * metal::max(disc - opening(radius * (1.0F - rim_width)), 0.0F) : disc;
        return float4(bright.rgb, disc.a);
    }
#endif
} effect_bokeh;

typedef struct SUBJECT(motion) effect_flash {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light of an exposure that a flash gives, 0 for none. What moves is then sharp within its streak");
    float moment PARAMETER(parameter_unit_one, 0.0F, 1.0F, "When it fires, from the opening of the shutter to its closing");
    float decay PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Share of the exposure in which it falls to a third, so a bright head trails off along the way. 0 for one that is over at once")
        USUAL(0.0F, 0.5F);
#ifdef __METAL_VERSION__
    MEANING("Mean of what an exposure sees, from what it sees between two moments before the shutter closes, as shares of it") template <typename Seen>
    [[gnu::always_inline]] auto operator()(const Seen seen) const -> decltype(seen(float2(0.0F, 1.0F))) {
        constexpr uint parts = 4U;
        const float left = 1.0F - moment;
        const float reach = decay > 0.0F ? -expm1(-left / decay) : 0.0F;
        const auto before = [&](const uint part) { return decay > 0.0F ? metal::max(left + decay * metal::log(1.0F - reach * float(part) / float(parts)), 0.0F) : left; };
        const auto lit = [&] {
            const auto even = share < 1.0F ? (1.0F - share) * seen(float2(0.0F, 1.0F)) : decltype(seen(float2(0.0F)))(0.0F);
            return fold(Steps<parts>(reach > 0.0F ? parts : 1U), even, [&](const uint part, const auto held) {
                return held + share / (reach > 0.0F ? float(parts) : 1.0F) * seen(float2(before(part + 1U), before(part)));
            });
        };
        return share > 0.0F ? lit() : seen(float2(0.0F, 1.0F));
    }
#endif
} effect_flash;

static_assert(sizeof(effect_bokeh) == 52U && alignof(effect_bokeh) == 4U && sizeof(effect_flash) == 12U && alignof(effect_flash) == 4U);
