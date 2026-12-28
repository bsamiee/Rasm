#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { leak_opening_limit = 255U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Light_leak {
    packed_float3 color MEANING("Linear light outside the camera");
    float exposure PARAMETER(parameter_unit_one, 0.0F, 65504.0F, "Light that falls on the film right at a gap") USUAL(0.0F, 32.0F);
    float peak PARAMETER(parameter_unit_one, 0.0F, 65504.0F, "Light at which a layer of the film holds no more, which turns the middle of a strong leak white") USUAL(1.0F, 8.0F);
    float transmission PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light each layer passes to the next. It comes through the base, so red takes it first, then green, then blue");
    float angle PARAMETER(parameter_unit_radian, -6.2831853F, 6.2831853F, "Side of the frame the gaps lie on, 0 for the left one");
    float place PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Middle of the gaps along that side in heights of the picture, 0 at the center") USUAL(-0.5F, 0.5F);
    float scatter PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Heights of the picture over which the gaps lie") USUAL(0.0F, 1.0F);
    float width PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Length of the widest gap in heights of the picture") USUAL(0.02F, 1.0F);
    float distance PARAMETER(parameter_unit_one, 0.0001F, 8.0F, "Way from a gap to the edge of the frame in heights of the picture, which softens its ends") USUAL(0.005F, 0.2F);
    float reach PARAMETER(parameter_unit_one, 0.0001F, 64.0F, "Heights of the picture after which the film base has taken all but 1/e of the light") USUAL(0.05F, 1.0F);
    float variation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which gaps differ in length, light and pace");
    float drift PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Heights of the picture a gap moves to either side as the camera is handled") USUAL(0.0F, 0.5F);
    float time MEANING("Phase of that movement in radians");
    uint32_t seed;
    uint32_t openings PARAMETER(parameter_unit_one, 0, leak_opening_limit, "Gaps") USUAL(1, 8);

#ifdef __METAL_VERSION__
    auto operator()(float2 uv, float aspect) const -> float3;
#endif
} Light_leak;

static_assert(sizeof(Light_leak) == 68U && alignof(Light_leak) == 4U);
static_assert(__builtin_offsetof(Light_leak, exposure) == 12U && __builtin_offsetof(Light_leak, openings) == 64U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto Light_leak::operator()(const float2 uv, const float aspect) const -> float3 {
    const float2 turn = bearing(angle);
    const float2 frame(aspect, 1.0F);
    const float2 point = ((uv - 0.5F) * frame) * rotation(turn);
    const float inside = metal::max(point.x + 0.5F * metal::dot(metal::abs(turn), frame), 0.0F);
    const float away = inside + distance;
    const auto gap = [&](const uint index, const float held) {
        const float3 draw = unit_draws(pcg(uint3(seed, index, 0U)));
        const float3 share = 1.0F - variation * draw;
        const float along = point.y - place - scatter * (draw.x - 0.5F) - drift * metal::sin(time * share.z + math_tau * draw.x);
        const float half_width = 0.5F * width * share.y;
        const float seen = metal::precise::atan2(2.0F * half_width * away, away * away + along * along - half_width * half_width);
        return held + share.x * seen / M_PI_F;
    };
    const auto exposed = [&] {
        const float light = exposure * metal::exp(-inside / reach) * fold(Steps<leak_opening_limit>(openings), 0.0F, gap);
        const float3 layers = float3(color) * light * float3(1.0F, transmission, transmission * transmission);
        return peak * -expm1(-layers / peak);
    };
    return exposure > 0.0F && peak > 0.0F ? exposed() : float3(0.0F);
}
#endif
