#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "graphics/shading/random/sequences.h"
#include "view.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { viewport_exposure_most_rays MEANING("Rays or suns of one pass") = 8U, viewport_exposure_most_total MEANING("Rays or suns a plan takes, over as many passes as they need") = 4096U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) viewport_exposure_reading : uint32_t {
    viewport_exposure_reading_received MEANING("Light that arrived, in the hours or the energy the suns state"),
    viewport_exposure_reading_share MEANING("Light that arrived over the light sent, from 0 to 1"),
    viewport_exposure_reading_shade MEANING("Share of the light sent that something took away")
} viewport_exposure_reading;

typedef struct viewport_sun {
    packed_float3 direction MEANING("Unit direction toward the sun");
    float light MEANING("Hours it stands there or the energy it sends in them, divided by the passes that repeat it");
} viewport_sun;

typedef struct viewport_exposure {
    shading_camera_view camera;
    packed_float3 up MEANING("Unit direction away from the ground, below which neither sun nor sky sends light");
    viewport_exposure_reading reading MEANING("Number written after each pass");
    uint32_t suns PARAMETER(parameter_unit_one, 0U, viewport_exposure_most_total, "Suns bound, a ray to each. 0 reads the sky");
    float rim PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Cosine of the angle from the middle of a sun to its rim. 1 casts a hard edge, 0.99998917 is the sun");
    float falloff PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which light weakens as the surface turns from the sun. 0 counts hours, 1 the energy that lands");
    uint32_t rays PARAMETER(parameter_unit_one, 1U, viewport_exposure_most_total, "Rays toward the sky") USUAL(8U, 256U);
    float contrast PARAMETER(parameter_unit_one, 0.0F, 0.995F, "Brightening of the sky from the horizon to the zenith, over their mean");
    float lift PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Height above its surface a ray starts at") USUAL(0.0F, 0.05F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance after which nothing hides light");
    uint32_t mask MEANING("Bits of the instances that hide light in the low 8. Any above them where curves are among those");
    uint32_t sequence MEANING("Rays spent before this pass, so passes add up");
} viewport_exposure;

static_assert(sizeof(viewport_sun) == 16U && alignof(viewport_sun) == 4U);
static_assert(sizeof(viewport_exposure) == 212U && alignof(viewport_exposure) == 4U);
static_assert(__builtin_offsetof(viewport_exposure, reading) == 172U && __builtin_offsetof(viewport_exposure, lift) == 196U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
namespace viewport {

template <typename Suns, typename Visible>
[[gnu::always_inline]] static inline auto exposed(const viewport_exposure settings, const Suns suns, const Surface surface, const uint2 pixel, const float2 before, const Visible visible) -> float2 {
    const float3 up(settings.up);
    const metal::float3x3 frame = shading::basis(surface.normal);
    const auto skyward = [&](const uint index) {
        const float3 direction = frame * sample_sequence(pixel, settings.sequence + index, 0U)(0U).hemisphere();
        const float altitude = metal::dot(up, direction);
        const float sent = 1.0F + metal::clamp(settings.contrast, 0.0F, 0.995F) * (2.0F * metal::max(altitude, 0.0F) - 1.0F);
        return float2(altitude > 0.0F ? sent * visible(direction) : 0.0F, sent);
    };
    const auto sunward = [&](const uint index) {
        const viewport_sun sun = suns[index];
        const float3 direction = shading::basis(float3(sun.direction)) * sample_sequence(pixel, settings.sequence, index)(0U).cap(1.0F - settings.rim);
        const float cosine = metal::dot(direction, surface.normal);
        const float landing = sun.light * metal::mix(1.0F, metal::saturate(cosine), settings.falloff);
        return float2(cosine > 0.0F && landing > 0.0F && metal::dot(direction, up) > 0.0F ? landing * visible(direction) : 0.0F, sun.light);
    };
    const bool sky = settings.suns == 0U;
    return fold(Steps<viewport_exposure_most_rays>(sky ? settings.rays : settings.suns), before, [&](const uint index, const float2 held) { return held + (sky ? skyward(index) : sunward(index)); });
}

static inline auto exposure_number(const viewport_exposure_reading reading, const float2 total) -> float {
    const float share = safe_div(total.x, total.y);
    switch (reading) {
    case viewport_exposure_reading_received:
        return total.x;
    case viewport_exposure_reading_share:
        return share;
    case viewport_exposure_reading_shade:
        return 1.0F - share;
    }
}

}
#endif
