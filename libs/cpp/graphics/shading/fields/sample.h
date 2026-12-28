#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/dual.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) field_lane : uint32_t {
    field_lane_x,
    field_lane_y,
    field_lane_z,
    field_lane_w,
    field_lane_each MEANING("Each lane of the control follows the lane of its own number"),
    field_lane_luminance MEANING("Rec.709 luminance of the first three")
} field_lane;

#ifdef __METAL_VERSION__

struct Field_sample {
    float4 value = 0.0F;
    float4 variance MEANING("What a pixel hides of it beyond the change its slope states") = 0.0F;
    metal::float2x4 slope = metal::float2x4(0.0F);
    metal::float2x2 curvature = metal::float2x2(0.0F);
    metal::float2x2 slope_covariance = metal::float2x2(0.0F);

    Field_sample() = default;

    explicit Field_sample(const float4 lanes, const metal::float2x4 rates = metal::float2x4(0.0F), const float4 hidden = 0.0F)
        : value(lanes), variance(hidden), slope(rates) {}

    Field_sample(const Dual<2> alone)
        : value(alone.value), variance(alone.variance), slope(float4(alone.slope.x), float4(alone.slope.y)), curvature(alone.curvature), slope_covariance(alone.slope_covariance) {}

    Field_sample(const Dual<2> x, const Dual<2> y, const Dual<2> z = Dual<2>(), const Dual<2> w = Dual<2>())
        : value(x.value, y.value, z.value, w.value),
          variance(x.variance, y.variance, z.variance, w.variance),
          slope(float4(x.slope.x, y.slope.x, z.slope.x, w.slope.x), float4(x.slope.y, y.slope.y, z.slope.y, w.slope.y)),
          curvature(x.curvature),
          slope_covariance(x.slope_covariance) {}

    auto routed(const field_lane named) const -> Field_sample { return named == field_lane_each ? *this : Field_sample(lane(named)); }

    auto lane(const field_lane named) const -> Dual<2> {
        const float4 weights = named == field_lane_luminance ? float4(luminance_weights(), 0.0F) : float4(uint4(0U, 1U, 2U, 3U) == uint(named));
        const float shape = float(named == field_lane_x);
        return {metal::dot(value, weights), weights * slope, curvature * shape, metal::dot(variance, weights * weights), slope_covariance * shape};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto beyond_slope(const Dual<2> whole) -> Dual<2> { return with<&Dual<2>::variance>(whole, metal::fdim(whole.variance, metal::length_squared(whole.slope) / 12.0F)); }

static inline auto beyond_slope(const Field_sample whole) -> Field_sample {
    return with<&Field_sample::variance>(whole, metal::fdim(whole.variance, (whole.slope[0] * whole.slope[0] + whole.slope[1] * whole.slope[1]) / 12.0F));
}

#endif
