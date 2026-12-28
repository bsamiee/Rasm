#pragma once

#include "damage.h"
#include "frame.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Light_leak_limit : uint32_t { light_leak_limit_leaks = 16U, light_leak_limit_openings = 255U } Light_leak_limit;

typedef struct SUBJECT(light) Light_leak {
    Film_frame frame SUPPLIED("Film the light falls on, and where the frame lies on it");
    film_place_code place MEANING("Whether the gaps stay with the camera, or the strip took the light before it ran");
    Film_span span MEANING("Frames the light falls on");
    packed_float3 color TINT("Color of the light outside, linear, 1 in each lane for white");
    float exposure PARAMETER(parameter_unit_one, 0.0F, 65504.0F, "Exposure right at a gap, 1 for the metered middle gray") USUAL(0.0F, 128.0F);
    uint32_t back PARAMETER(parameter_unit_one, 0, 1, "Whether the light comes through the base, which red takes first, then green, then blue. Light on the emulsion goes the other way");
    float transmission PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light each layer passes to the next");
    float angle PARAMETER(parameter_unit_radian, -6.2831853F, 6.2831853F, "Side the gaps lie on, 0 for the left one. On the strip a quarter turn is the end of a roll");
    float along PARAMETER(parameter_unit_micrometer, -1.0e+6F, 1.0e+6F, "Middle of the gaps along that side, from the middle of the frame");
    float scatter PARAMETER(parameter_unit_micrometer, 0.0F, 1.0e+7F, "Length over which the gaps lie") USUAL(0.0F, 4.0e+4F);
    float width PARAMETER(parameter_unit_micrometer, 0.0F, 1.0e+6F, "Length of the widest gap") USUAL(300.0F, 2.0e+4F);
    float distance PARAMETER(parameter_unit_micrometer, 1.0F, 1.0e+6F, "Way from a gap to the edge of the frame, which softens the ends of its light") USUAL(100.0F, 5000.0F);
    float reach PARAMETER(parameter_unit_micrometer, 1.0F, 1.0e+7F, "Distance over which the film takes all but 1/e of the light") USUAL(1000.0F, 2.0e+4F);
    float variation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which gaps differ in length and light");
    float drift PARAMETER(parameter_unit_micrometer, 0.0F, 1.0e+6F, "Deviation of a gap's place as the camera is handled") USUAL(0.0F, 1.0e+4F);
    float pace PARAMETER(parameter_unit_hertz, 0.0F, 1000.0F, "Changes of that place and of the light each second") USUAL(0.0F, 12.0F);
    float flicker PARAMETER(parameter_unit_stop, 0.0F, 8.0F, "Deviation of the light from frame to frame") USUAL(0.0F, 1.0F);
    float interval PARAMETER(parameter_unit_one, 0.0F, 1.0e+5F, "Frames in one turn of the roll, after which fog on the strip comes back. 0 for fog that falls once") USUAL(0.0F, 48.0F);
    uint32_t openings PARAMETER(parameter_unit_one, 0, light_leak_limit_openings, "Gaps") USUAL(1, 8);
    uint32_t seed SEED("Draw of these gaps alone");

#ifdef __METAL_VERSION__
    auto operator()(float2 point) const -> float4;
#endif
} Light_leak;

static_assert(sizeof(Light_leak) == 136U && alignof(Light_leak) == 4U);

// --- [VALUES] --------------------------------------------------------------------------

PRESET Light_leak light_leak_camera_back = {
    .place = film_place_code_gate,
    .color = {1.0F, 0.95F, 0.86F},
    .exposure = 24.0F,
    .back = 1U,
    .transmission = 0.29F,
    .scatter = 1.8e+4F,
    .width = 6500.0F,
    .distance = 900.0F,
    .reach = 5600.0F,
    .variation = 0.6F,
    .drift = 2600.0F,
    .pace = 1.0F,
    .flicker = 0.4F,
    .openings = 3U
};
PRESET Light_leak light_leak_edge_fog = {
    .place = film_place_code_strip,
    .span = {.count = 72U, .fade = 24.0F},
    .color = {1.0F, 0.95F, 0.86F},
    .exposure = 12.0F,
    .back = 1U,
    .transmission = 0.4F,
    .scatter = 9.0e+4F,
    .width = 3.0e+4F,
    .distance = 2500.0F,
    .reach = 3800.0F,
    .variation = 0.8F,
    .interval = 9.0F,
    .openings = 5U
};
PRESET Light_leak light_leak_roll_end = {
    .place = film_place_code_strip,
    .color = {1.0F, 0.95F, 0.86F},
    .exposure = 400.0F,
    .transmission = 0.55F,
    .angle = 1.5707964F,
    .width = 1.0e+6F,
    .distance = 4000.0F,
    .reach = 1.1e+4F,
    .openings = 1U
};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"

inline auto Light_leak::operator()(const float2 point) const -> float4 {
    const bool strip = place == film_place_code_strip;
    const metal::float2x2 axes = rotation(frame.gauge.travel);
    const float2 half_picture = 0.5F * float2(frame.gauge.picture);
    const float2 half_frame = strip ? metal::float2x2(metal::abs(axes[0]), metal::abs(axes[1])) * half_picture : half_picture;
    const float pitch = frame.gauge.pitch;
    const float2 ran = frame.after(span.first, point);
    const float turn_length = interval * pitch;
    const float turned = strip && turn_length > 0.0F ? turn_length * metal::max(metal::rint(ran.y / turn_length), 0.0F) : 0.0F;
    const float2 from = strip ? float2(ran.x, ran.y - turned) : point;
    const float2 inward = bearing(angle);
    const float inside = metal::max(metal::dot(from, inward) + metal::dot(metal::abs(inward), half_frame), 0.0F);
    const float beside = wedge(inward, from) - along;
    const float away = inside + distance;
    const float level = span.level(float(frame.index) + (strip ? (axes * point).y / pitch : 0.0F));
    const uint field = frame.draws(seed ^ 0x6C65616BU);
    const auto gap = [&](const uint index, const float held) {
        const float4 draw = unit_draws(field, index);
        const float moved = strip || drift <= 0.0F ? 0.0F : drift * frame.drift(field + index, pace);
        const float offset = beside - scatter * (draw.x - 0.5F) - moved;
        const float half_width = 0.5F * width * (1.0F - variation * draw.y);
        const float seen = metal::precise::atan2(2.0F * half_width * away, away * away + offset * offset - half_width * half_width);
        return held + (1.0F - variation * draw.z) * seen / M_PI_F;
    };
    const auto exposed = [&] {
        const float swing = strip ? 0.0F : flicker * frame.drift(~field, pace);
        const float light = exposure * level * metal::exp2(swing) * metal::exp(-inside / reach) * fold(Steps<light_leak_limit_openings>(openings), 0.0F, gap);
        const float3 passed(1.0F, transmission, transmission * transmission);
        const float3 layers = float3(color) * light * (back != 0U ? passed : passed.zyx);
        return float4(layers, 0.5F * (layers.g + layers.b));
    };
    return exposure > 0.0F && level > 0.0F ? exposed() : float4(0.0F);
}

static inline auto leaked(const float4 picture, const float4 layers) -> float4 {
    constexpr float middle_gray = 0.18F;
    return float4(picture.rgb + metal::max(picture.a - picture.rgb, 0.0F) * (1.0F - metal::exp(-middle_gray * layers.rgb)), picture.a);
}
#endif
