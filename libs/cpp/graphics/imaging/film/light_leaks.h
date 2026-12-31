#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"

#include "damage.h"
#include "frame.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_light_leak_limit : uint32_t {
    imaging_light_leak_limit_leaks = 16U,
    imaging_light_leak_limit_openings = 255U
} imaging_light_leak_limit;

typedef struct SUBJECT(light) imaging_light_leak {
    imaging_film_frame frame SUPPLIED("Film the light falls on, and where the frame lies on it");
    imaging_film_place place MEANING("Whether the gaps stay with the camera, or the strip took the light before it ran");
    imaging_film_span span MEANING("Frames the light falls on");
    packed_float3 color TINT("Color of the light outside, linear, 1 in each lane for white");
    float exposure PARAMETER(parameter_unit_one, 0.0F, 65504.0F, "Exposure right at a gap, 1 for the metered middle gray") USUAL(0.0F, 128.0F);
    uint32_t back PARAMETER(parameter_unit_one, 0, 1, "Whether the light comes through the base, which red takes first, then green, then blue. Light on the emulsion goes the other way");
    float transmission PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light each layer passes to the next");
    float angle PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Side the gaps lie on, 0 for the left one. On the strip a quarter turn is the end of a roll") USUAL(-3.1415927F, 3.1415927F);
    float along PARAMETER(parameter_unit_micrometer, -1.0e+6F, 1.0e+6F, "Middle of the gaps along that side, from the middle of the frame");
    float scatter PARAMETER(parameter_unit_micrometer, 0.0F, 1.0e+7F, "Length over which the gaps lie") USUAL(0.0F, 4.0e+4F);
    float width PARAMETER(parameter_unit_micrometer, 0.0F, 1.0e+6F, "Length of the widest gap") USUAL(300.0F, 2.0e+4F);
    float distance PARAMETER(parameter_unit_micrometer, 1.0F, 1.0e+6F, "Way from a gap to the edge of the frame, which softens the ends of its light") USUAL(100.0F, 5000.0F);
    packed_float2 slot PARAMETER(parameter_unit_micrometer, 0.0F, 1.0e+6F, "Mask opening from the film edge, zero width for no mask") LANES("inset", "width");
    float reach PARAMETER(parameter_unit_micrometer, 1.0F, 1.0e+7F, "Distance over which the film takes all but 1/e of the light") USUAL(1000.0F, 2.0e+4F);
    float variation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which gaps differ in length and light");
    float drift PARAMETER(parameter_unit_micrometer, 0.0F, 1.0e+6F, "Deviation of a gap's place as the camera is handled") USUAL(0.0F, 1.0e+4F);
    float pace PARAMETER(parameter_unit_hertz, 0.0F, 1000.0F, "Changes of that place and of the light each second") USUAL(0.0F, 12.0F);
    float flicker PARAMETER(parameter_unit_stop, 0.0F, 8.0F, "Deviation of the light from frame to frame") USUAL(0.0F, 1.0F);
    float interval PARAMETER(parameter_unit_one, 0.0F, 1.0e+5F, "Frames in one turn of the roll, after which fog on the strip comes back. 0 for fog that falls once") USUAL(0.0F, 48.0F);
    uint32_t openings PARAMETER(parameter_unit_one, 0, imaging_light_leak_limit_openings, "Gaps") USUAL(1, 8);
    uint32_t seed SEED("Draw of these gaps alone");

#ifdef __METAL_VERSION__
    auto operator()(const float2 point) const -> float4 {
        const bool strip = place == imaging_film_place_strip;
        const metal::float2x2 axes = frame.axes();
        const float2 half_picture = 0.5F * float2(frame.gauge.picture);
        const float2 half_frame = strip ? imaging_film_frame::rotated_extent(axes, half_picture) : half_picture;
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
            const float edge = slot.x - inside;
            const float visible = slot.y > 0.0F ? shape_coverage(edge, frame.pixel) - shape_coverage(edge + slot.y, frame.pixel) : 1.0F;
            const float light = exposure * level * visible * metal::exp2(swing) * metal::exp(-inside / reach) * fold(Steps<imaging_light_leak_limit_openings>(openings), 0.0F, gap);
            const float3 passed(1.0F, transmission, transmission * transmission);
            const float3 layers = float3(color) * light * (back != 0U ? passed : passed.zyx);
            return float4(layers, 0.5F * (layers.g + layers.b));
        };
        return exposure > 0.0F && level > 0.0F ? exposed() : float4(0.0F);
    }
#endif
} imaging_light_leak;

static_assert(sizeof(imaging_light_leak) == 156U && alignof(imaging_light_leak) == 4U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto leaked(const float4 picture, const float4 layers) -> float4 {
    constexpr float middle_gray = 0.18F;
    return float4(picture.rgb + metal::max(picture.a - picture.rgb, 0.0F) * (1.0F - metal::exp(-middle_gray * layers.rgb)), picture.a);
}

#endif
