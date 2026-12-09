#pragma once

#include "metal/shaders/shared/distortion.h"
#include "metal/shaders/shared/sampling.h"
#include "metal/shaders/shared/shader_types.h"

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

#ifdef __METAL_VERSION__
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

inline auto extent_of(const rasm_metal_projection_parameters lens) -> float2 { return float2(float(lens.width), float(lens.height)); }

inline auto window_of(const rasm_metal_projection_parameters lens) -> Window { return {float2(lens.center), float2(lens.size)}; }

inline auto to_window(const rasm_metal_projection_parameters lens, const Window window, const float2 pixel) -> float2 {
    return (pixel - 0.5F * extent_of(lens)) * window.size / (extent_of(lens) * float2(1.0F, -1.0F)) + window.center;
}

inline auto from_window(const rasm_metal_projection_parameters lens, const Window window, const float2 plane) -> float2 {
    return (plane - window.center) * (extent_of(lens) * float2(1.0F, -1.0F)) / window.size + 0.5F * extent_of(lens);
}

inline auto centered(const rasm_metal_projection_parameters lens, const float2 pixel) -> float2 { return (pixel - 0.5F * extent_of(lens)) * float2(1.0F, -1.0F) / float(lens.width); }

inline auto uncentered(const rasm_metal_projection_parameters lens, const float2 point) -> float2 { return point * float2(1.0F, -1.0F) * float(lens.width) + 0.5F * extent_of(lens); }

inline auto circle(const rasm_metal_projection_parameters lens) -> float { return float(metal::min(lens.width, lens.height)) / float(lens.width); }

inline auto distorting(const rasm_metal_projection_parameters lens) -> bool { return lens.kind == rasm_metal_projection_code_rectilinear && lens.has_distortion != 0; }

inline auto lens_window(const rasm_metal_projection_parameters lens, const device rasm_metal_table_texture& edges) -> Optional<Window> {
    if (lens.kind != rasm_metal_projection_code_fitted) {
        return {window_of(lens), true};
    }
    const float4 left = edges.read(uint2(0, 0));
    const float4 right = edges.read(uint2(0, 1));
    const float4 top = edges.read(uint2(0, 2));
    const float4 bottom = edges.read(uint2(0, 3));
    const float2 lowest = metal::min(metal::min(left.xy, right.xy), metal::min(top.xy, bottom.xy));
    const float2 highest = -metal::min(metal::min(left.zw, right.zw), metal::min(top.zw, bottom.zw));
    const float2 low = metal::mix(float2(-left.z, -top.w), lowest, lens.alpha);
    const float2 high = metal::mix(float2(right.x, bottom.y), highest, lens.alpha);
    const Window window = {(low + high) / float2(2.0F, -2.0F), high - low};
    return {window, metal::all(metal::isfinite(window.center)) && metal::all(metal::isfinite(window.size)) && metal::all(window.size > 0.0F)};
}

inline auto rotated(const rasm_metal_packed_quaternion turn, const float3 vector) -> float3 {
    const float3 twice = 2.0F * float3(turn.x, turn.y, turn.z);
    const float3 spin = turn.w * twice;
    const float3 square = float3(turn.x, turn.y, turn.z) * twice;
    const float3 paired = float3(turn.x * twice.y, turn.x * twice.z, turn.y * twice.z);
    return float3(vector.x * (1.0F - square.y - square.z) + vector.y * (paired.x - spin.z) + vector.z * (paired.y + spin.y),
                  vector.x * (paired.x + spin.z) + vector.y * (1.0F - square.x - square.z) + vector.z * (paired.z - spin.x),
                  vector.x * (paired.y - spin.y) + vector.y * (paired.z + spin.x) + vector.z * (1.0F - square.x - square.y));
}

inline auto radial_direction(const rasm_metal_projection_parameters lens, const float2 pixel, const float cut, const float theta) -> Optional<float3> {
    const float2 point = centered(lens, pixel);
    const float azimuth = metal::atan2(point.y, point.x);
    return {float3(metal::cos(azimuth) * metal::sin(theta), metal::sin(azimuth) * metal::sin(theta), -metal::cos(theta)), theta <= cut};
}

inline auto radial_located(const rasm_metal_projection_parameters lens, const float3 view, const float cut, const float scale, const rasm_metal_projection_code kind) -> Optional<float2> {
    const float theta = metal::atan2(metal::length(view.xy), -view.z);
    const float azimuth = metal::atan2(view.y, view.x);
    const float reach = kind == rasm_metal_projection_code_equidistant ? theta / scale
                        : kind == rasm_metal_projection_code_equisolid ? scale * metal::sin(theta / 2.0F)
                                                                       : metal::tan(theta / 2.0F) / scale;
    return {uncentered(lens, float2(metal::cos(azimuth), metal::sin(azimuth)) * reach), theta <= cut};
}

inline auto panini_scale(const rasm_metal_projection_parameters lens, const float unit) -> float2 {
    float cosine = 0.0F;
    const float sine = metal::sincos(lens.sweep / 2.0F, cosine);
    return float2(lens.panini.x / unit + cosine / unit, 2.0F * sine);
}

inline auto panini_bend(const rasm_metal_projection_parameters lens, const float cosine, const float sine) -> float {
    return lens.panini.y == 0.0F || cosine <= 0.0F ? cosine : metal::fma(lens.panini.y * sine, sine / (1.0F + cosine), cosine);
}

inline auto panini_covers(const rasm_metal_projection_parameters lens, const float cosine, const float bend) -> bool {
    return lens.panini.x + cosine > 0.0F && metal::fma(lens.panini.x, cosine, 1.0F) > 0.0F && (lens.panini.y == 0.0F || (cosine > 0.0F && bend > 0.0F));
}

inline auto direction(const rasm_metal_projection_parameters lens, const Window window, const float2 pixel) -> Optional<float3> {
    switch (lens.kind) {
    case rasm_metal_projection_code_rectilinear:
    case rasm_metal_projection_code_fitted: {
        const float2 plane = to_window(lens, window, pixel);
        const Optional<float2> straight = distorting(lens) ? ideal(lens.distortion, plane * float2(1.0F, -1.0F)) : Optional<float2>{plane * float2(1.0F, -1.0F), true};
        return {metal::normalize(float3(straight.value * float2(1.0F, -1.0F), -1.0F)), straight.has_value};
    }
    case rasm_metal_projection_code_orthographic:
        return {float3(0.0F, 0.0F, -1.0F), true};
    case rasm_metal_projection_code_equirectangular: {
        const float longitude = (metal::fmod(pixel.x, extent_of(lens).x) / extent_of(lens).x - 0.5F) * 2.0F * M_PI_F;
        const float latitude = (0.5F - metal::fmod(pixel.y, 2.0F * extent_of(lens).y) / extent_of(lens).y) * M_PI_F;
        return {float3(metal::sin(longitude) * metal::cos(latitude), metal::sin(latitude), -metal::cos(longitude) * metal::cos(latitude)), true};
    }
    case rasm_metal_projection_code_cylindrical: {
        const float2 plane = to_window(lens, window, pixel);
        const float latitude = metal::atan(plane.y);
        return {float3(metal::sin(plane.x) * metal::cos(latitude), metal::sin(latitude), -metal::cos(plane.x) * metal::cos(latitude)), true};
    }
    case rasm_metal_projection_code_equidistant:
        return radial_direction(lens, pixel, lens.sweep / 2.0F, metal::length(centered(lens, pixel)) * lens.sweep / circle(lens));
    case rasm_metal_projection_code_equisolid:
        return radial_direction(lens, pixel, lens.sweep / 2.0F, 2.0F * metal::asin(metal::length(centered(lens, pixel)) / (2.0F * lens.focal_ratio)));
    case rasm_metal_projection_code_stereographic:
        return radial_direction(lens, pixel, M_PI_F, 2.0F * metal::atan(metal::length(centered(lens, pixel)) * 2.0F * metal::tan(lens.sweep / 4.0F)));
    case rasm_metal_projection_code_panini: {
        const float unit = metal::max(lens.panini.x, 1.0F);
        const float2 scale = panini_scale(lens, unit);
        const float2 point = centered(lens, pixel) * scale.y;
        const float horizontal = point.x / unit;
        const float reach = point.x * (lens.panini.x / unit) / metal::length(float2(scale.x, horizontal));
        const float turn = metal::atan2(horizontal, scale.x) + metal::asin(reach);
        float cosine = 0.0F;
        const float sine = metal::sincos(turn, cosine);
        const float bend = panini_bend(lens, cosine, sine);
        const float vertical = (point.y * (lens.panini.x / unit + cosine / unit) / scale.x) * (lens.panini.y == 0.0F ? 1.0F : cosine / bend);
        const float3 view = float3(sine, vertical, -cosine);
        return {metal::normalize(view / metal::max(1.0F, metal::abs(vertical))), metal::abs(reach) <= 1.0F && panini_covers(lens, cosine, bend) && metal::isfinite(vertical)};
    }
    }
}

inline auto located(const rasm_metal_projection_parameters lens, const Window window, const float3 view) -> Optional<float2> {
    switch (lens.kind) {
    case rasm_metal_projection_code_rectilinear:
    case rasm_metal_projection_code_fitted: {
        const float2 pinhole = view.xy / -view.z;
        const Optional<float2> plane = distorting(lens) ? distorted(lens.distortion, pinhole * float2(1.0F, -1.0F)) : Optional<float2>{pinhole * float2(1.0F, -1.0F), true};
        return {from_window(lens, window, plane.value * float2(1.0F, -1.0F)), -view.z > 0.0F && plane.has_value};
    }
    case rasm_metal_projection_code_orthographic:
        return {from_window(lens, window, view.xy), -view.z > 0.0F};
    case rasm_metal_projection_code_equirectangular:
        return {float2((metal::atan2(view.x, -view.z) / (2.0F * M_PI_F) + 0.5F) * extent_of(lens).x, (0.5F - metal::atan2(view.y, metal::length(view.xz)) / M_PI_F) * extent_of(lens).y), true};
    case rasm_metal_projection_code_cylindrical: {
        const float radius = metal::length(view.xz);
        return {from_window(lens, window, float2(metal::atan2(view.x, -view.z), view.y / radius)), radius > 0.0F};
    }
    case rasm_metal_projection_code_equidistant:
        return radial_located(lens, view, lens.sweep / 2.0F, lens.sweep / circle(lens), lens.kind);
    case rasm_metal_projection_code_equisolid:
        return radial_located(lens, view, lens.sweep / 2.0F, 2.0F * lens.focal_ratio, lens.kind);
    case rasm_metal_projection_code_stereographic:
        return radial_located(lens, view, metal::nextafter(M_PI_F, 0.0F), 2.0F * metal::tan(lens.sweep / 4.0F), lens.kind);
    case rasm_metal_projection_code_panini: {
        const float radius = metal::length(view.xz);
        const float cosine = -view.z / radius;
        const float2 normalized = view.xy / radius;
        const float bend = panini_bend(lens, cosine, normalized.x);
        const float unit = metal::max(lens.panini.x, 1.0F);
        const float2 scale = panini_scale(lens, unit);
        const float gain = scale.x / (lens.panini.x / unit + cosine / unit);
        const float vertical = lens.panini.y == 0.0F ? normalized.y : (normalized.y / cosine) * bend;
        const float2 pixel = uncentered(lens, float2(normalized.x, vertical) * gain / scale.y);
        return {pixel, radius > 0.0F && panini_covers(lens, cosine, bend) && metal::all(metal::isfinite(pixel))};
    }
    }
}

inline auto view_depth(const rasm_metal_projection_parameters lens, const float3 view) -> float {
    return lens.kind == rasm_metal_projection_code_rectilinear || lens.kind == rasm_metal_projection_code_fitted || lens.kind == rasm_metal_projection_code_orthographic ? -view.z
                                                                                                                                                                         : metal::length(view);
}

inline auto ray(const rasm_metal_projection_parameters lens, const Window window, const float2 pixel) -> Optional<Ray> {
    const Optional<float3> heading = direction(lens, window, pixel);
    const float3 origin = lens.kind == rasm_metal_projection_code_orthographic ? float3(to_window(lens, window, pixel), 0.0F) : float3(0.0F);
    return {{origin, heading.value}, metal::all(metal::isfinite(pixel)) && heading.has_value};
}

inline auto projected(const rasm_metal_projection_parameters lens, const Window window, const float3 view) -> Optional<Projected> {
    const Optional<float2> point = located(lens, window, view);
    return {{point.value, view_depth(lens, view)}, metal::all(metal::isfinite(view)) && metal::any(view != 0.0F) && point.has_value};
}

inline auto projection_point(const rasm_metal_projection_parameters lens, const float2 pixel, const float depth) -> float3 {
    const Optional<Ray> traced = ray(lens, window_of(lens), pixel);
    return traced.has_value ? traced.value.origin + traced.value.direction * (depth / view_depth(lens, traced.value.direction)) : float3(metal::numeric_limits<float>::quiet_NaN());
}

inline auto reprojected(
    const rasm_metal_projection_parameters output, const Window from, const rasm_metal_projection_parameters input, const Window into, const rasm_metal_packed_quaternion turn, const float2 pixel)
    -> Optional<float2> {
    const Optional<float3> heading = direction(output, from, pixel);
    const Optional<float2> point = located(input, into, rotated(turn, heading.value));
    return {point.value, metal::all(metal::isfinite(pixel)) && heading.has_value && point.has_value};
}

inline auto illumination(const rasm_metal_projection_parameters lens, const float2 pixel) -> Optional<float> {
    const Optional<Ray> traced = ray(lens, window_of(lens), pixel);
    const float squared = traced.value.direction.z * traced.value.direction.z;
    return {squared * squared, traced.has_value};
}

inline auto world_point(const rasm_metal_camera_parameters camera, const float2 pixel, const float depth) -> float3 {
    return (transform(camera.view_to_world) * float4(projection_point(camera.lens, pixel, depth), 1.0F)).xyz;
}

inline auto viewed(const rasm_metal_camera_parameters camera, const float3 offset) -> float3 {
    const metal::float4x4 placed = transform(camera.view_to_world);
    return float3(metal::dot(offset, placed[0].xyz), metal::dot(offset, placed[1].xyz), metal::dot(offset, placed[2].xyz));
}

inline auto camera_pixel(const rasm_metal_camera_parameters camera, const float3 world) -> Optional<Projected> {
    return projected(camera.lens, window_of(camera.lens), viewed(camera, world - transform(camera.view_to_world)[3].xyz));
}

inline auto distant(const rasm_metal_camera_parameters camera, const float3 heading) -> Optional<Projected> {
    const Optional<Projected> seen = projected(camera.lens, window_of(camera.lens), viewed(camera, heading));
    return {{seen.value.point, INFINITY}, camera.lens.kind != rasm_metal_projection_code_orthographic && seen.has_value};
}
#endif
