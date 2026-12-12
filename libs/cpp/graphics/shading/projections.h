#pragma once

#include "distortion.h"
#include "primitives.h"
#include "sampling.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_metal_projection_code {
    rasm_metal_projection_code_rectilinear,
    rasm_metal_projection_code_fitted,
    rasm_metal_projection_code_orthographic,
    rasm_metal_projection_code_equirectangular,
    rasm_metal_projection_code_cylindrical,
    rasm_metal_projection_code_equidistant,
    rasm_metal_projection_code_equisolid,
    rasm_metal_projection_code_stereographic,
    rasm_metal_projection_code_panini,
} rasm_metal_projection_code;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_metal_projection_parameters {
    rasm_metal_projection_code kind;
    uint32_t upright;
    uint32_t width;
    uint32_t height;
    rasm_metal_wrap_mode_code across;
    rasm_metal_wrap_mode_code down;
    packed_float2 center;
    packed_float2 size;
    uint32_t has_distortion;
    rasm_metal_lens_distortion_parameters distortion;
    float sweep;
    float focal_ratio;
    packed_float2 panini;
    float alpha;
} rasm_metal_projection_parameters;

typedef struct rasm_metal_camera_parameters {
    rasm_metal_packed_float4x4 view_to_world;
    rasm_metal_projection_parameters lens;
} rasm_metal_camera_parameters;

static_assert(sizeof(rasm_metal_projection_parameters) == 88U, "rasm_metal_projection_parameters size");
static_assert(alignof(rasm_metal_projection_parameters) == 4U, "rasm_metal_projection_parameters alignment");
static_assert(__builtin_offsetof(rasm_metal_projection_parameters, upright) == 4U, "rasm_metal_projection_parameters.upright offset");
static_assert(__builtin_offsetof(rasm_metal_projection_parameters, width) == 8U, "rasm_metal_projection_parameters.width offset");
static_assert(__builtin_offsetof(rasm_metal_projection_parameters, height) == 12U, "rasm_metal_projection_parameters.height offset");
static_assert(__builtin_offsetof(rasm_metal_projection_parameters, across) == 16U, "rasm_metal_projection_parameters.across offset");
static_assert(__builtin_offsetof(rasm_metal_projection_parameters, down) == 20U, "rasm_metal_projection_parameters.down offset");
static_assert(__builtin_offsetof(rasm_metal_projection_parameters, center) == 24U, "rasm_metal_projection_parameters.center offset");
static_assert(__builtin_offsetof(rasm_metal_projection_parameters, size) == 32U, "rasm_metal_projection_parameters.size offset");
static_assert(__builtin_offsetof(rasm_metal_projection_parameters, has_distortion) == 40U, "rasm_metal_projection_parameters.has_distortion offset");
static_assert(__builtin_offsetof(rasm_metal_projection_parameters, distortion) == 44U, "rasm_metal_projection_parameters.distortion offset");
static_assert(__builtin_offsetof(rasm_metal_projection_parameters, sweep) == 68U, "rasm_metal_projection_parameters.sweep offset");
static_assert(__builtin_offsetof(rasm_metal_projection_parameters, focal_ratio) == 72U, "rasm_metal_projection_parameters.focal_ratio offset");
static_assert(__builtin_offsetof(rasm_metal_projection_parameters, panini) == 76U, "rasm_metal_projection_parameters.panini offset");
static_assert(__builtin_offsetof(rasm_metal_projection_parameters, alpha) == 84U, "rasm_metal_projection_parameters.alpha offset");
static_assert(sizeof(rasm_metal_camera_parameters) == 152U, "rasm_metal_camera_parameters size");
static_assert(alignof(rasm_metal_camera_parameters) == 4U, "rasm_metal_camera_parameters alignment");
static_assert(__builtin_offsetof(rasm_metal_camera_parameters, lens) == 64U, "rasm_metal_camera_parameters.lens offset");

#ifdef __METAL_VERSION__
#include "optics.h"

struct Window {
    float2 center;
    float2 size;
};

struct Ray {
    float3 origin;
    float3 direction;
};

struct Projected {
    float2 point;
    float depth;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto extent_of(const rasm_metal_projection_parameters lens) -> float2 { return float2(float(lens.width), float(lens.height)); }

static inline auto window_of(const rasm_metal_projection_parameters lens) -> Window { return {float2(lens.center), float2(lens.size)}; }

static inline auto to_window(const rasm_metal_projection_parameters lens, const Window window, const float2 pixel) -> float2 {
    return (pixel - 0.5F * extent_of(lens)) * (window.size / (extent_of(lens) * float2(1.0F, -1.0F))) + window.center;
}

static inline auto distorting(const rasm_metal_projection_parameters lens) -> bool { return lens.kind == rasm_metal_projection_code_rectilinear && lens.has_distortion != 0; }

static inline auto lens_window(const rasm_metal_projection_parameters lens, const rasm_metal_table_texture edges) -> Optional<Window> {
    const auto fitted = [&] {
        const float4 left = edges.read(uint2(0, 0));
        const float4 right = edges.read(uint2(0, 1));
        const float4 top = edges.read(uint2(0, 2));
        const float4 bottom = edges.read(uint2(0, 3));
        const float2 lowest = metal::min(metal::min(left.xy, right.xy), metal::min(top.xy, bottom.xy));
        const float2 highest = -metal::min(metal::min(left.zw, right.zw), metal::min(top.zw, bottom.zw));
        const float2 low = metal::mix(float2(-left.z, -top.w), lowest, lens.alpha);
        const float2 high = metal::mix(float2(right.x, bottom.y), highest, lens.alpha);
        const Window window = {(low + high) / float2(2.0F, -2.0F), high - low};
        return Optional<Window>{window, metal::all(metal::isfinite(float4(window.center, window.size))) && metal::all(window.size > 0.0F)};
    };
    return lens.kind == rasm_metal_projection_code_fitted ? fitted() : Optional<Window>{window_of(lens), true};
}

static inline auto rotated(const rasm_metal_packed_quaternion turn, const float3 vector) -> float3 {
    const float3 axis = float4(turn).xyz;
    const float3 twice = 2.0F * metal::cross(axis, vector);
    return vector + turn.w * twice + metal::cross(axis, twice);
}

static inline auto radial_scale(const rasm_metal_projection_parameters lens) -> float2 {
    const float scale = lens.kind == rasm_metal_projection_code_equidistant ? lens.sweep * float(lens.width) / (2.0F * float(metal::min(lens.width, lens.height)))
                        : lens.kind == rasm_metal_projection_code_equisolid ? 0.5F / lens.focal_ratio
                                                                            : 2.0F * metal::tan(lens.sweep / 4.0F);
    return float2(scale, 1.0F / scale);
}

static inline auto panini_frame(const rasm_metal_projection_parameters lens) -> float4 {
    const float inverse = 1.0F / metal::max(lens.panini.x, 1.0F);
    return float4(lens.panini.x * inverse, (lens.panini.x + metal::cos(lens.sweep / 2.0F)) * inverse, 2.0F * metal::sin(lens.sweep / 2.0F), inverse);
}

static inline auto panini_bend(const rasm_metal_projection_parameters lens, const float cosine, const float sine) -> float {
    return lens.panini.y == 0.0F || cosine <= 0.0F ? cosine : metal::fma(lens.panini.y * sine, sine / (1.0F + cosine), cosine);
}

static inline auto panini_covers(const rasm_metal_projection_parameters lens, const float cosine, const float bend) -> bool {
    return lens.panini.x + cosine > 0.0F && metal::fma(lens.panini.x, cosine, 1.0F) > 0.0F && (lens.panini.y == 0.0F || (cosine > 0.0F && bend > 0.0F));
}

[[gnu::flatten]] static inline auto direction(const rasm_metal_projection_parameters lens, const Window window, const float2 pixel) -> Optional<float3> {
    const auto centered = [&] { return (pixel - 0.5F * extent_of(lens)) * (float2(1.0F, -1.0F) / float(lens.width)); };
    const auto pinhole = [&] {
        const float2 plane = to_window(lens, window, pixel) * float2(1.0F, -1.0F);
        const Optional<float2> straight = distorting(lens) ? undistorted(lens.distortion, plane) : Optional<float2>{plane, true};
        return Optional<float3>{metal::normalize(float3(straight.value * float2(1.0F, -1.0F), -1.0F)), straight.has_value};
    };
    const auto equirectangular = [&] {
        const float2 turn = (metal::fmod(pixel, float2(1.0F, 2.0F) * extent_of(lens)) * (1.0F / extent_of(lens)) - 0.5F) * float2(2.0F, -1.0F);
        const float2 cosine = metal::cospi(turn);
        return Optional<float3>{float3(metal::sinpi(turn.x) * cosine.y, metal::sinpi(turn.y), -cosine.x * cosine.y), true};
    };
    const auto cylindrical = [&] {
        const float2 plane = to_window(lens, window, pixel);
        return Optional<float3>{metal::normalize(float3(metal::sin(plane.x), plane.y, -metal::cos(plane.x))), true};
    };
    const auto radial = [&] {
        const float2 point = centered();
        const float reach = metal::length(point);
        const float measure = reach * radial_scale(lens).x;
        const float2 turn = lens.kind == rasm_metal_projection_code_equidistant ? float2(metal::cos(measure), metal::sin(measure))
                            : lens.kind == rasm_metal_projection_code_equisolid ? float2(metal::sqrt((1.0F - measure) * (1.0F + measure)), measure)
                                                                                : metal::normalize(float2(1.0F, measure));
        const bool inside = lens.kind == rasm_metal_projection_code_equidistant ? measure <= lens.sweep / 4.0F
                            : lens.kind == rasm_metal_projection_code_equisolid ? metal::asin(measure) <= lens.sweep / 4.0F
                                                                                : !metal::isnan(measure);
        return Optional<float3>{float3(point * metal::select(0.0F, 2.0F * turn.x * turn.y / reach, reach > 0.0F), turn.y * turn.y - turn.x * turn.x), inside};
    };
    const auto panini = [&] {
        const auto [ratio, span, height, inverse] = panini_frame(lens);
        const float2 point = centered() * height;
        const float horizontal = point.x * inverse;
        const float hypotenuse = metal::length(float2(span, horizontal));
        const float reach = point.x * ratio / hypotenuse;
        const float2 turn = (float2(span, horizontal) * metal::sqrt((1.0F - reach) * (1.0F + reach)) + float2(-horizontal, span) * reach) / hypotenuse;
        const float bend = panini_bend(lens, turn.x, turn.y);
        const float vertical = point.y * (ratio + turn.x * inverse) / span * (lens.panini.y == 0.0F ? 1.0F : turn.x / bend);
        return Optional<float3>{metal::normalize(float3(turn.y, vertical, -turn.x)), metal::abs(reach) <= 1.0F && panini_covers(lens, turn.x, bend) && metal::isfinite(vertical)};
    };
    return lens.kind == rasm_metal_projection_code_rectilinear || lens.kind == rasm_metal_projection_code_fitted ? pinhole()
           : lens.kind == rasm_metal_projection_code_orthographic                                                ? Optional<float3>{float3(0.0F, 0.0F, -1.0F), true}
           : lens.kind == rasm_metal_projection_code_equirectangular                                             ? equirectangular()
           : lens.kind == rasm_metal_projection_code_cylindrical                                                 ? cylindrical()
           : lens.kind == rasm_metal_projection_code_panini                                                      ? panini()
                                                                                                                 : radial();
}

[[gnu::flatten]] static inline auto located(const rasm_metal_projection_parameters lens, const Window window, const float3 view) -> Optional<float2> {
    const auto from_window = [&](const float2 plane) { return (plane - window.center) * (extent_of(lens) * float2(1.0F, -1.0F) / window.size) + 0.5F * extent_of(lens); };
    const auto uncentered = [&](const float2 point) { return point * float2(1.0F, -1.0F) * float(lens.width) + 0.5F * extent_of(lens); };
    const auto pinhole = [&] {
        const float2 plane = view.xy / -view.z * float2(1.0F, -1.0F);
        const Optional<float2> bent = distorting(lens) ? distorted(lens.distortion, plane) : Optional<float2>{plane, true};
        return Optional<float2>{from_window(bent.value * float2(1.0F, -1.0F)), -view.z > 0.0F && bent.has_value};
    };
    const auto equirectangular = [&] {
        const float2 turn = metal::atan2(view.xy, float2(-view.z, metal::length(view.xz)));
        return Optional<float2>{(turn * float2(0.5F * M_1_PI_F, -M_1_PI_F) + 0.5F) * extent_of(lens), true};
    };
    const auto cylindrical = [&] {
        const float radius = metal::length(view.xz);
        return Optional<float2>{from_window(float2(metal::atan2(view.x, -view.z), view.y / radius)), radius > 0.0F};
    };
    const auto radial = [&] {
        const float radius = metal::length(view.xy);
        const float theta = metal::atan2(radius, -view.z);
        const float bisected = theta / 2.0F;
        const float reach = (lens.kind == rasm_metal_projection_code_equidistant    ? bisected
                                : lens.kind == rasm_metal_projection_code_equisolid ? metal::sin(bisected)
                                                                                    : metal::tan(bisected))
                            * radial_scale(lens).y;
        const float2 azimuth = metal::select(float2(metal::copysign(1.0F, view.x), 0.0F), view.xy / radius, bool2(radius > 0.0F));
        return Optional<float2>{uncentered(azimuth * reach), theta <= (lens.kind == rasm_metal_projection_code_stereographic ? metal::nextafter(M_PI_F, 0.0F) : lens.sweep / 2.0F)};
    };
    const auto panini = [&] {
        const auto [ratio, span, height, inverse] = panini_frame(lens);
        const float radius = metal::length(view.xz);
        const float3 bearing = float3(view.xy, -view.z) / radius;
        const float bend = panini_bend(lens, bearing.z, bearing.x);
        const float vertical = lens.panini.y == 0.0F ? bearing.y : bearing.y / bearing.z * bend;
        const float2 pixel = uncentered(float2(bearing.x, vertical) * (span / height / (ratio + bearing.z * inverse)));
        return Optional<float2>{pixel, radius > 0.0F && panini_covers(lens, bearing.z, bend) && metal::all(metal::isfinite(pixel))};
    };
    return lens.kind == rasm_metal_projection_code_rectilinear || lens.kind == rasm_metal_projection_code_fitted ? pinhole()
           : lens.kind == rasm_metal_projection_code_orthographic                                                ? Optional<float2>{from_window(view.xy), -view.z > 0.0F}
           : lens.kind == rasm_metal_projection_code_equirectangular                                             ? equirectangular()
           : lens.kind == rasm_metal_projection_code_cylindrical                                                 ? cylindrical()
           : lens.kind == rasm_metal_projection_code_panini                                                      ? panini()
                                                                                                                 : radial();
}

static inline auto view_depth(const rasm_metal_projection_parameters lens, const float3 view) -> float {
    return lens.kind == rasm_metal_projection_code_rectilinear || lens.kind == rasm_metal_projection_code_fitted || lens.kind == rasm_metal_projection_code_orthographic ? -view.z
                                                                                                                                                                         : metal::length(view);
}

static inline auto ray(const rasm_metal_projection_parameters lens, const Window window, const float2 pixel) -> Optional<Ray> {
    const Optional<float3> heading = direction(lens, window, pixel);
    const float3 origin = lens.kind == rasm_metal_projection_code_orthographic ? float3(to_window(lens, window, pixel), 0.0F) : float3(0.0F);
    return {{origin, heading.value}, metal::all(metal::isfinite(pixel)) && heading.has_value};
}

static inline auto projected(const rasm_metal_projection_parameters lens, const Window window, const float3 view) -> Optional<Projected> {
    const Optional<float2> point = located(lens, window, view);
    return {{point.value, view_depth(lens, view)}, metal::all(metal::isfinite(view)) && metal::any(view != 0.0F) && point.has_value};
}

static inline auto projection_point(const rasm_metal_projection_parameters lens, const float2 pixel, const float depth) -> float3 {
    const Optional<Ray> traced = ray(lens, window_of(lens), pixel);
    return traced.has_value ? traced.value.origin + traced.value.direction * (depth / view_depth(lens, traced.value.direction)) : float3(metal::numeric_limits<float>::quiet_NaN());
}

static inline auto reprojected(
    const rasm_metal_projection_parameters output, const Window from, const rasm_metal_projection_parameters input, const Window into, const rasm_metal_packed_quaternion turn, const float2 pixel)
    -> Optional<float2> {
    const Optional<float3> heading = direction(output, from, pixel);
    const Optional<float2> point = located(input, into, rotated(turn, heading.value));
    return {point.value, metal::all(metal::isfinite(pixel)) && heading.has_value && point.has_value};
}

static inline auto illumination(const rasm_metal_projection_parameters lens, const float2 pixel) -> Optional<float> {
    const Optional<Ray> traced = ray(lens, window_of(lens), pixel);
    const float3 heading = traced.value.direction;
    return {relative_illumination(heading.z * heading.z, metal::length_squared(heading.xy)), traced.has_value};
}

static inline auto world_point(const rasm_metal_camera_parameters camera, const float2 pixel, const float depth) -> float3 {
    return (transform(camera.view_to_world) * float4(projection_point(camera.lens, pixel, depth), 1.0F)).xyz;
}

static inline auto viewed(const rasm_metal_camera_parameters camera, const float3 offset) -> float3 {
    const metal::float4x4 placed = transform(camera.view_to_world);
    return offset * metal::float3x3(placed[0].xyz, placed[1].xyz, placed[2].xyz);
}

static inline auto camera_pixel(const rasm_metal_camera_parameters camera, const float3 world) -> Optional<Projected> {
    return projected(camera.lens, window_of(camera.lens), viewed(camera, world - transform(camera.view_to_world)[3].xyz));
}

static inline auto distant(const rasm_metal_camera_parameters camera, const float3 heading) -> Optional<Projected> {
    const Optional<Projected> seen = projected(camera.lens, window_of(camera.lens), viewed(camera, heading));
    return {{seen.value.point, INFINITY}, camera.lens.kind != rasm_metal_projection_code_orthographic && seen.has_value};
}
#endif
