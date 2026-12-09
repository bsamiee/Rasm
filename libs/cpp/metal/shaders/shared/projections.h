#pragma once

#include "metal/shaders/shared/distortion.h"
#include "metal/shaders/shared/sampling.h"
#include "metal/shaders/shared/shader_types.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum ProjectionCode {
    ProjectionCodeRectilinear,
    ProjectionCodeFitted,
    ProjectionCodeOrthographic,
    ProjectionCodeEquirectangular,
    ProjectionCodeCylindrical,
    ProjectionCodeEquidistant,
    ProjectionCodeEquisolid,
    ProjectionCodeStereographic,
    ProjectionCodePanini,
} ProjectionCode;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct ProjectionParameters {
    ProjectionCode Kind;
    uint32_t Upright;
    uint32_t Width;
    uint32_t Height;
    WrapModeCode Across;
    WrapModeCode Down;
    packed_float2 Center;
    packed_float2 Size;
    uint32_t HasDistortion;
    LensDistortionParameters Distortion;
    float Sweep;
    float FocalRatio;
    packed_float2 Panini;
    float Alpha;
} ProjectionParameters;

typedef struct CameraParameters {
    packed_float4x4 ViewToWorld;
    ProjectionParameters Lens;
} CameraParameters;

typedef struct FittedEdges {
    ProjectionParameters Lens;
} FittedEdges;

#ifdef __METAL_VERSION__
struct Window {
    float2 Center;
    float2 Size;
};

struct Ray {
    float3 Origin;
    float3 Direction;
};

struct Projected {
    float2 Point;
    float Depth;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto extent_of(const ProjectionParameters lens) -> float2 { return float2(float(lens.Width), float(lens.Height)); }

inline auto window_of(const ProjectionParameters lens) -> Window { return {float2(lens.Center), float2(lens.Size)}; }

inline auto to_window(const ProjectionParameters lens, const Window window, const float2 pixel) -> float2 {
    return (pixel - 0.5F * extent_of(lens)) * window.Size / (extent_of(lens) * float2(1.0F, -1.0F)) + window.Center;
}

inline auto from_window(const ProjectionParameters lens, const Window window, const float2 plane) -> float2 {
    return (plane - window.Center) * (extent_of(lens) * float2(1.0F, -1.0F)) / window.Size + 0.5F * extent_of(lens);
}

inline auto centered(const ProjectionParameters lens, const float2 pixel) -> float2 { return (pixel - 0.5F * extent_of(lens)) * float2(1.0F, -1.0F) / float(lens.Width); }

inline auto uncentered(const ProjectionParameters lens, const float2 point) -> float2 { return point * float2(1.0F, -1.0F) * float(lens.Width) + 0.5F * extent_of(lens); }

inline auto circle(const ProjectionParameters lens) -> float { return float(metal::min(lens.Width, lens.Height)) / float(lens.Width); }

inline auto distorting(const ProjectionParameters lens) -> bool { return lens.Kind == ProjectionCodeRectilinear && lens.HasDistortion != 0; }

inline auto fitted_window(const ProjectionParameters lens, const device TableTexture& edges) -> Optional<Window> {
    const float4 left = edges.read(uint2(0, 0));
    const float4 right = edges.read(uint2(0, 1));
    const float4 top = edges.read(uint2(0, 2));
    const float4 bottom = edges.read(uint2(0, 3));
    const float2 lowest = metal::min(metal::min(left.xy, right.xy), metal::min(top.xy, bottom.xy));
    const float2 highest = -metal::min(metal::min(left.zw, right.zw), metal::min(top.zw, bottom.zw));
    const float2 low = metal::mix(float2(-left.z, -top.w), lowest, lens.Alpha);
    const float2 high = metal::mix(float2(right.x, bottom.y), highest, lens.Alpha);
    const Window window = {(low + high) / float2(2.0F, -2.0F), high - low};
    return {window, metal::all(metal::isfinite(window.Center)) && metal::all(metal::isfinite(window.Size)) && metal::all(window.Size > 0.0F)};
}

inline auto rotated(const packed_quaternion turn, const float3 vector) -> float3 {
    const float3 twice = 2.0F * float3(turn.x, turn.y, turn.z);
    const float3 spin = turn.w * twice;
    const float3 square = float3(turn.x, turn.y, turn.z) * twice;
    const float3 paired = float3(turn.x * twice.y, turn.x * twice.z, turn.y * twice.z);
    return float3(vector.x * (1.0F - square.y - square.z) + vector.y * (paired.x - spin.z) + vector.z * (paired.y + spin.y),
                  vector.x * (paired.x + spin.z) + vector.y * (1.0F - square.x - square.z) + vector.z * (paired.z - spin.x),
                  vector.x * (paired.y - spin.y) + vector.y * (paired.z + spin.x) + vector.z * (1.0F - square.x - square.y));
}

inline auto radial_direction(const ProjectionParameters lens, const float2 pixel, const float cut, const float theta) -> Optional<float3> {
    const float2 point = centered(lens, pixel);
    const float azimuth = metal::atan2(point.y, point.x);
    return {float3(metal::cos(azimuth) * metal::sin(theta), metal::sin(azimuth) * metal::sin(theta), -metal::cos(theta)), theta <= cut};
}

inline auto radial_located(const ProjectionParameters lens, const float3 view, const float cut, const float scale, const ProjectionCode kind) -> Optional<float2> {
    const float theta = metal::atan2(metal::length(view.xy), -view.z);
    const float azimuth = metal::atan2(view.y, view.x);
    const float reach = kind == ProjectionCodeEquidistant ? theta / scale : kind == ProjectionCodeEquisolid ? scale * metal::sin(theta / 2.0F) : metal::tan(theta / 2.0F) / scale;
    return {uncentered(lens, float2(metal::cos(azimuth), metal::sin(azimuth)) * reach), theta <= cut};
}

inline auto panini_scale(const ProjectionParameters lens, const float unit) -> float2 {
    float cosine = 0.0F;
    const float sine = metal::sincos(lens.Sweep / 2.0F, cosine);
    return float2(lens.Panini.x / unit + cosine / unit, 2.0F * sine);
}

inline auto panini_bend(const ProjectionParameters lens, const float cosine, const float sine) -> float {
    return lens.Panini.y == 0.0F || cosine <= 0.0F ? cosine : metal::fma(lens.Panini.y * sine, sine / (1.0F + cosine), cosine);
}

inline auto panini_covers(const ProjectionParameters lens, const float cosine, const float bend) -> bool {
    return lens.Panini.x + cosine > 0.0F && metal::fma(lens.Panini.x, cosine, 1.0F) > 0.0F && (lens.Panini.y == 0.0F || (cosine > 0.0F && bend > 0.0F));
}

inline auto direction(const ProjectionParameters lens, const Window window, const float2 pixel) -> Optional<float3> {
    switch (lens.Kind) {
    case ProjectionCodeRectilinear:
    case ProjectionCodeFitted: {
        const float2 plane = to_window(lens, window, pixel);
        const Optional<float2> straight = distorting(lens) ? ideal(lens.Distortion, plane * float2(1.0F, -1.0F)) : Optional<float2>{plane * float2(1.0F, -1.0F), true};
        return {metal::normalize(float3(straight.Value * float2(1.0F, -1.0F), -1.0F)), straight.HasValue};
    }
    case ProjectionCodeOrthographic:
        return {float3(0.0F, 0.0F, -1.0F), true};
    case ProjectionCodeEquirectangular: {
        const float longitude = (metal::fmod(pixel.x, extent_of(lens).x) / extent_of(lens).x - 0.5F) * 2.0F * M_PI_F;
        const float latitude = (0.5F - metal::fmod(pixel.y, 2.0F * extent_of(lens).y) / extent_of(lens).y) * M_PI_F;
        return {float3(metal::sin(longitude) * metal::cos(latitude), metal::sin(latitude), -metal::cos(longitude) * metal::cos(latitude)), true};
    }
    case ProjectionCodeCylindrical: {
        const float2 plane = to_window(lens, window, pixel);
        const float latitude = metal::atan(plane.y);
        return {float3(metal::sin(plane.x) * metal::cos(latitude), metal::sin(latitude), -metal::cos(plane.x) * metal::cos(latitude)), true};
    }
    case ProjectionCodeEquidistant:
        return radial_direction(lens, pixel, lens.Sweep / 2.0F, metal::length(centered(lens, pixel)) * lens.Sweep / circle(lens));
    case ProjectionCodeEquisolid:
        return radial_direction(lens, pixel, lens.Sweep / 2.0F, 2.0F * metal::asin(metal::length(centered(lens, pixel)) / (2.0F * lens.FocalRatio)));
    case ProjectionCodeStereographic:
        return radial_direction(lens, pixel, M_PI_F, 2.0F * metal::atan(metal::length(centered(lens, pixel)) * 2.0F * metal::tan(lens.Sweep / 4.0F)));
    case ProjectionCodePanini: {
        const float unit = metal::max(lens.Panini.x, 1.0F);
        const float2 scale = panini_scale(lens, unit);
        const float2 point = centered(lens, pixel) * scale.y;
        const float horizontal = point.x / unit;
        const float reach = point.x * (lens.Panini.x / unit) / metal::length(float2(scale.x, horizontal));
        const float turn = metal::atan2(horizontal, scale.x) + metal::asin(reach);
        float cosine = 0.0F;
        const float sine = metal::sincos(turn, cosine);
        const float bend = panini_bend(lens, cosine, sine);
        const float vertical = (point.y * (lens.Panini.x / unit + cosine / unit) / scale.x) * (lens.Panini.y == 0.0F ? 1.0F : cosine / bend);
        const float3 view = float3(sine, vertical, -cosine);
        return {metal::normalize(view / metal::max(1.0F, metal::abs(vertical))), metal::abs(reach) <= 1.0F && panini_covers(lens, cosine, bend) && metal::isfinite(vertical)};
    }
    }
}

inline auto located(const ProjectionParameters lens, const Window window, const float3 view) -> Optional<float2> {
    switch (lens.Kind) {
    case ProjectionCodeRectilinear:
    case ProjectionCodeFitted: {
        const float2 pinhole = view.xy / -view.z;
        const Optional<float2> plane = distorting(lens) ? distorted(lens.Distortion, pinhole * float2(1.0F, -1.0F)) : Optional<float2>{pinhole * float2(1.0F, -1.0F), true};
        return {from_window(lens, window, plane.Value * float2(1.0F, -1.0F)), -view.z > 0.0F && plane.HasValue};
    }
    case ProjectionCodeOrthographic:
        return {from_window(lens, window, view.xy), -view.z > 0.0F};
    case ProjectionCodeEquirectangular:
        return {float2((metal::atan2(view.x, -view.z) / (2.0F * M_PI_F) + 0.5F) * extent_of(lens).x, (0.5F - metal::atan2(view.y, metal::length(view.xz)) / M_PI_F) * extent_of(lens).y), true};
    case ProjectionCodeCylindrical: {
        const float radius = metal::length(view.xz);
        return {from_window(lens, window, float2(metal::atan2(view.x, -view.z), view.y / radius)), radius > 0.0F};
    }
    case ProjectionCodeEquidistant:
        return radial_located(lens, view, lens.Sweep / 2.0F, lens.Sweep / circle(lens), lens.Kind);
    case ProjectionCodeEquisolid:
        return radial_located(lens, view, lens.Sweep / 2.0F, 2.0F * lens.FocalRatio, lens.Kind);
    case ProjectionCodeStereographic:
        return radial_located(lens, view, metal::nextafter(M_PI_F, 0.0F), 2.0F * metal::tan(lens.Sweep / 4.0F), lens.Kind);
    case ProjectionCodePanini: {
        const float radius = metal::length(view.xz);
        const float cosine = -view.z / radius;
        const float2 normalized = view.xy / radius;
        const float bend = panini_bend(lens, cosine, normalized.x);
        const float unit = metal::max(lens.Panini.x, 1.0F);
        const float2 scale = panini_scale(lens, unit);
        const float gain = scale.x / (lens.Panini.x / unit + cosine / unit);
        const float vertical = lens.Panini.y == 0.0F ? normalized.y : (normalized.y / cosine) * bend;
        const float2 pixel = uncentered(lens, float2(normalized.x, vertical) * gain / scale.y);
        return {pixel, radius > 0.0F && panini_covers(lens, cosine, bend) && metal::all(metal::isfinite(pixel))};
    }
    }
}

inline auto view_depth(const ProjectionParameters lens, const float3 view) -> float {
    return lens.Kind == ProjectionCodeRectilinear || lens.Kind == ProjectionCodeFitted || lens.Kind == ProjectionCodeOrthographic ? -view.z : metal::length(view);
}

inline auto ray(const ProjectionParameters lens, const Window window, const float2 pixel) -> Optional<Ray> {
    const Optional<float3> heading = direction(lens, window, pixel);
    const float3 origin = lens.Kind == ProjectionCodeOrthographic ? float3(to_window(lens, window, pixel), 0.0F) : float3(0.0F);
    return {{origin, heading.Value}, metal::all(metal::isfinite(pixel)) && heading.HasValue};
}

inline auto projected(const ProjectionParameters lens, const Window window, const float3 view) -> Optional<Projected> {
    const Optional<float2> point = located(lens, window, view);
    return {{point.Value, view_depth(lens, view)}, metal::all(metal::isfinite(view)) && metal::any(view != 0.0F) && point.HasValue};
}

inline auto projection_point(const ProjectionParameters lens, const float2 pixel, const float depth) -> float3 {
    const Optional<Ray> traced = ray(lens, window_of(lens), pixel);
    return traced.HasValue ? traced.Value.Origin + traced.Value.Direction * (depth / view_depth(lens, traced.Value.Direction)) : float3(metal::numeric_limits<float>::quiet_NaN());
}

inline auto reprojected(const ProjectionParameters output, const Window from, const ProjectionParameters input, const Window into, const packed_quaternion turn, const float2 pixel)
    -> Optional<float2> {
    const Optional<float3> heading = direction(output, from, pixel);
    const Optional<float2> point = located(input, into, rotated(turn, heading.Value));
    return {point.Value, metal::all(metal::isfinite(pixel)) && heading.HasValue && point.HasValue};
}

inline auto illumination(const ProjectionParameters lens, const float2 pixel) -> Optional<float> {
    const Optional<Ray> traced = ray(lens, window_of(lens), pixel);
    const float squared = traced.Value.Direction.z * traced.Value.Direction.z;
    return {squared * squared, traced.HasValue};
}

inline auto world_point(const CameraParameters camera, const float2 pixel, const float depth) -> float3 {
    return (transform(camera.ViewToWorld) * float4(projection_point(camera.Lens, pixel, depth), 1.0F)).xyz;
}

inline auto viewed(const CameraParameters camera, const float3 offset) -> float3 {
    const metal::float4x4 placed = transform(camera.ViewToWorld);
    return float3(metal::dot(offset, placed[0].xyz), metal::dot(offset, placed[1].xyz), metal::dot(offset, placed[2].xyz));
}

inline auto camera_pixel(const CameraParameters camera, const float3 world) -> Optional<Projected> {
    return projected(camera.Lens, window_of(camera.Lens), viewed(camera, world - transform(camera.ViewToWorld)[3].xyz));
}

inline auto distant(const CameraParameters camera, const float3 heading) -> Optional<Projected> {
    const Optional<Projected> seen = projected(camera.Lens, window_of(camera.Lens), viewed(camera, heading));
    return {{seen.Value.Point, INFINITY}, camera.Lens.Kind != ProjectionCodeOrthographic && seen.HasValue};
}
#endif
