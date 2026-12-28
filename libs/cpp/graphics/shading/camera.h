#pragma once

#include "distortion.h"
#include "parameter.h"
#include "primitives.h"
#include "textures.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/light/optics.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
constexpr constant float depth_background_limit = 1e9F;
constexpr constant float2 image_to_view_axis(1.0F, -1.0F);
#endif

// --- [TYPES] ---------------------------------------------------------------------------

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

typedef enum __attribute__((enum_extensibility(closed))) metal_projection_code {
    metal_projection_code_rectilinear,
    metal_projection_code_fitted,
    metal_projection_code_orthographic,
    metal_projection_code_equirectangular,
    metal_projection_code_cylindrical,
    metal_projection_code_equidistant,
    metal_projection_code_equisolid,
    metal_projection_code_stereographic,
    metal_projection_code_panini
} metal_projection_code;

typedef struct metal_projection_parameters {
    metal_projection_code kind;
    uint32_t upright;
    uint32_t width;
    uint32_t height;
    metal_wrap_mode_code across;
    metal_wrap_mode_code down;
    packed_float2 center;
    packed_float2 size;
    uint32_t has_distortion;
    metal_lens_distortion_parameters distortion;
    float sweep;
    float focal_ratio;
    packed_float2 panini;
    float alpha;
} metal_projection_parameters;

typedef struct metal_camera_parameters {
    metal_packed_float4x4 view_to_world;
    metal_projection_parameters lens;
} metal_camera_parameters;

typedef struct metal_depth_coding {
    float scale MEANING("Meters for each unit stored, or units of one over a meter");
    float offset MEANING("Meters where 0 is stored, or one over them");
    float empty MEANING("Stored number that marks a pixel without a surface");
    uint32_t reciprocal MEANING("1 where scale and offset give one over the meters, as a perspective depth buffer stores");

#ifdef __METAL_VERSION__
    auto operator()(const float stored) const -> float {
#pragma METAL fp math_mode(safe)
        const float line = metal::fma(scale, stored, offset);
        const float meters = reciprocal != 0U ? 1.0F / line : line;
        return stored != empty && meters > 0.0F && meters < depth_background_limit ? meters : INFINITY;
    }

    auto octaves(const float stored) const -> float {
#pragma METAL fp math_mode(safe)
        const float line = metal::fma(scale, stored, offset);
        const float level = metal::copysign(1.0F, 0.5F - float(reciprocal)) * metal::fast::log2(line);
        return stored != empty && line > 0.0F && level < metal::log2(depth_background_limit) ? level : INFINITY;
    }
#endif
} metal_depth_coding;

typedef struct metal_depth_view {
    metal_camera_parameters camera;
    metal_depth_coding depth;
    packed_float2 jitter MEANING("Pixels the whole picture is moved right and down in this frame");
} metal_depth_view;

static_assert(sizeof(metal_projection_code) == 4U && alignof(metal_projection_code) == 4U);
static_assert(sizeof(metal_projection_parameters) == 88U && alignof(metal_projection_parameters) == 4U);
static_assert(sizeof(metal_camera_parameters) == 152U && alignof(metal_camera_parameters) == 4U);
static_assert(sizeof(metal_depth_coding) == 16U && alignof(metal_depth_coding) == 4U);
static_assert(sizeof(metal_depth_view) == 176U && alignof(metal_depth_view) == 4U);
static_assert(__builtin_offsetof(metal_depth_view, depth) == 152U && __builtin_offsetof(metal_depth_view, jitter) == 168U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__
struct Window {
    float2 center;
    float2 size;
};

struct Projected {
    float2 point;
    float depth;
};

struct Funnel_section {
    float center;
    float width;
};

struct Funnel_sample {
    float2 point;
    float2 scale;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Profile>
static inline auto funnel_source(const float2 point, const float2 ends, const float source_center, const Profile profile) -> Funnel_sample {
    const float height = metal::max(ends.y - ends.x, 1e-4F);
    const float along = (point.y - ends.x) / height;
    const Funnel_section section = profile(along);
    const float width = metal::max(section.width, 1e-3F);
    return {float2(source_center + (point.x - section.center) / width, along), float2(width, height)};
}

// --- [CLIP_SPACE]

namespace shading {

static inline auto clip_to_ndc(const float2 pixel, const float2 size) -> float2 { return pixel / size * float2(2.0F, -2.0F) + float2(-1.0F, 1.0F); }

static inline auto ndc_to_pixel(const float2 ndc, const float2 size) -> float2 { return (ndc * float2(0.5F, -0.5F) + 0.5F) * size; }

static inline auto on_screen(const float4 clip, const uint2 size) -> float4 { return float4(ndc_to_pixel(clip.xy / clip.w, float2(size)), clip.z / clip.w, clip.w); }

}

// --- [WINDOWS]

static inline auto extent_of(const metal_projection_parameters lens) -> float2 { return float2(float(lens.width), float(lens.height)); }

static inline auto window_of(const metal_projection_parameters lens) -> Window { return {float2(lens.center), float2(lens.size)}; }

static inline auto to_window(const metal_projection_parameters lens, const Window window, const float2 pixel) -> float2 {
    const float2 extent = extent_of(lens);
    return metal::fma(pixel - 0.5F * extent, image_to_view_axis * window.size / extent, window.center);
}

static inline auto from_window(const metal_projection_parameters lens, const Window window, const float2 view) -> float2 {
    const float2 extent = extent_of(lens);
    return metal::fma(view - window.center, image_to_view_axis * extent / window.size, 0.5F * extent);
}

static inline auto sensor_window(const metal_projection_parameters lens) -> Window { return {float2(0.0F), extent_of(lens) / float(lens.width)}; }

static inline auto lens_window(const metal_projection_parameters lens, const metal_table_texture edges) -> Window {
    const auto fitted = [&] {
        const float4 left = edges.read(uint2(0, 0));
        const float4 right = edges.read(uint2(0, 1));
        const float4 top = edges.read(uint2(0, 2));
        const float4 bottom = edges.read(uint2(0, 3));
        const float2 lowest = metal::min(metal::min(left.xy, right.xy), metal::min(top.xy, bottom.xy));
        const float2 highest = -metal::min(metal::min(left.zw, right.zw), metal::min(top.zw, bottom.zw));
        const float2 low = metal::mix(float2(-left.z, -top.w), lowest, lens.alpha);
        const float2 high = metal::mix(float2(right.x, bottom.y), highest, lens.alpha);
        return Window{(low + high) / float2(2.0F, -2.0F), present(high - low, present(float4(low, high)) && metal::all(high > low))};
    };
    return lens.kind == metal_projection_code_fitted ? fitted() : window_of(lens);
}

// --- [LENSES]

static inline auto distorting(const metal_projection_parameters lens) -> bool { return lens.kind == metal_projection_code_rectilinear && lens.has_distortion != 0; }

static inline auto panini_frame(const metal_projection_parameters lens) -> float4 {
    const float inverse = 1.0F / metal::max(lens.panini.x, 1.0F);
    return float4(lens.panini.x * inverse, (lens.panini.x + metal::cos(lens.sweep / 2.0F)) * inverse, 2.0F * metal::sin(lens.sweep / 2.0F), inverse);
}

static inline auto panini_bend(const metal_projection_parameters lens, const float cosine) -> float { return cosine > 0.0F ? metal::mix(cosine, 1.0F, lens.panini.y) : cosine; }

static inline auto panini_covers(const metal_projection_parameters lens, const float cosine, const float bend) -> bool {
    return lens.panini.x + cosine > 0.0F && metal::fma(lens.panini.x, cosine, 1.0F) > 0.0F && (lens.panini.y == 0.0F || (cosine > 0.0F && bend > 0.0F));
}

static inline auto fisheye_scale(const metal_projection_parameters lens) -> float {
    switch (lens.kind) {
    case metal_projection_code_equidistant:
        return 0.5F * lens.sweep * float(lens.width) / float(metal::min(lens.width, lens.height));
    case metal_projection_code_equisolid:
        return 0.5F / lens.focal_ratio;
    case metal_projection_code_stereographic:
        return 2.0F * metal::tan(lens.sweep * 0.25F);
    case metal_projection_code_rectilinear:
    case metal_projection_code_fitted:
    case metal_projection_code_orthographic:
    case metal_projection_code_equirectangular:
    case metal_projection_code_cylindrical:
    case metal_projection_code_panini:
        return 0.0F;
    }
}

[[gnu::flatten]] static inline auto direction(const metal_projection_parameters lens, const Window window, const float2 pixel) -> float3 {
#pragma METAL fp math_mode(safe)
    const auto fisheye = [&](const auto half_turn) __attribute__((always_inline)) {
        const float2 point = to_window(lens, sensor_window(lens), pixel);
        const float reach = metal::length(point);
        const float3 turn = half_turn(reach * fisheye_scale(lens));
        const float2 plane = reach > 0.0F ? point * (2.0F * turn.x * turn.y / reach) : float2(0.0F);
        return present(float3(plane, turn.y * turn.y - turn.x * turn.x), turn.z != 0.0F);
    };
    const auto panini = [&] {
        const auto [ratio, span, height, inverse] = panini_frame(lens);
        const float2 point = to_window(lens, sensor_window(lens), pixel) * height;
        const float horizontal = point.x * inverse;
        const float hypotenuse = metal::length(float2(span, horizontal));
        const float reach = point.x * ratio / hypotenuse;
        const float2 turn = (float2(span, horizontal) * metal::sqrt(metal::max(0.0F, (1.0F - reach) * (1.0F + reach))) + float2(-horizontal, span) * reach) / hypotenuse;
        const float bend = panini_bend(lens, turn.x);
        const float vertical = point.y * (ratio + turn.x * inverse) / span * (lens.panini.y == 0.0F ? 1.0F : turn.x / bend);
        return present(metal::normalize(float3(turn.y, vertical, -turn.x)), metal::abs(reach) <= 1.0F && panini_covers(lens, turn.x, bend) && metal::isfinite(vertical));
    };
    const auto heading = [&]() -> float3 {
        switch (lens.kind) {
        case metal_projection_code_rectilinear:
        case metal_projection_code_fitted: {
            const float2 plane = to_window(lens, window, pixel);
            const float2 point = distorting(lens) ? undistorted(lens.distortion, plane * image_to_view_axis) * image_to_view_axis : plane;
            return present(point) ? safe_normalize(float3(point, -1.0F)) : float3(NAN);
        }
        case metal_projection_code_orthographic:
            return float3(0.0F, 0.0F, -1.0F);
        case metal_projection_code_equirectangular: {
            const float2 extent = extent_of(lens);
            const float2 turn = metal::fma(metal::precise::fmod(pixel, float2(1.0F, 2.0F) * extent), float2(2.0F, -1.0F) / extent, float2(-1.0F, 0.5F));
            const float2 cosine = metal::cospi(turn);
            return float3(metal::sinpi(turn.x) * cosine.y, metal::sinpi(turn.y), -cosine.x * cosine.y);
        }
        case metal_projection_code_cylindrical: {
            const float2 plane = to_window(lens, window, pixel);
            const float2 turn = bearing(plane.x);
            return present(plane) ? safe_normalize(float3(turn.y, plane.y, -turn.x)) : float3(NAN);
        }
        case metal_projection_code_equidistant:
            return fisheye([edge = metal::min(lens.sweep * 0.25F, M_PI_2_F)](const float measure) { return float3(bearing(measure), float(measure <= edge)); });
        case metal_projection_code_equisolid:
            return fisheye(
                [limit = metal::sin(lens.sweep / 4.0F)](const float measure) { return float3(metal::sqrt(metal::max(0.0F, (1.0F - measure) * (1.0F + measure))), measure, float(measure <= limit)); });
        case metal_projection_code_stereographic:
            return fisheye([](const float measure) { return float3(metal::normalize(float2(1.0F, measure)), 1.0F); });
        case metal_projection_code_panini:
            return panini();
        }
    };
    return present(pixel) ? heading() : float3(NAN);
}

[[gnu::flatten]] static inline auto located(const metal_projection_parameters lens, const Window window, const float3 view) -> float2 {
#pragma METAL fp math_mode(safe)
    const auto heading = [&] { return view / metal::max3(metal::abs(view.x), metal::abs(view.y), metal::abs(view.z)); };
    const auto fisheye = [&](const auto mapped, const bool bounded) __attribute__((always_inline)) {
        const float3 forward = heading();
        const float radius = metal::length(forward.xy);
        const float theta = metal::precise::atan2(radius, -forward.z);
        const float2 azimuth = radius > 0.0F ? forward.xy / radius : float2(metal::copysign(1.0F, forward.x), 0.0F);
        const float2 point = azimuth * (mapped(theta * 0.5F) / fisheye_scale(lens));
        return present(from_window(lens, sensor_window(lens), point), bounded ? theta <= lens.sweep * 0.5F : theta < M_PI_F);
    };
    const auto panini = [&] {
        const auto [ratio, span, height, inverse] = panini_frame(lens);
        const float3 forward = heading();
        const float radius = metal::length(forward.xz);
        const float3 bearing = float3(forward.xy, -forward.z) / (radius > 0.0F ? radius : 1.0F);
        const float bend = panini_bend(lens, bearing.z);
        const float vertical = lens.panini.y == 0.0F ? bearing.y : safe_div(bearing.y, bearing.z) * bend;
        const float2 pixel = from_window(lens, sensor_window(lens), float2(bearing.x, vertical) * (span / height / (ratio + bearing.z * inverse)));
        return present(pixel, radius > 0.0F && panini_covers(lens, bearing.z, bend) && present(pixel));
    };
    const auto pixel = [&]() -> float2 {
        switch (lens.kind) {
        case metal_projection_code_rectilinear:
        case metal_projection_code_fitted: {
            const float2 plane = view.xy / (view.z < 0.0F ? -view.z : 1.0F);
            const float2 point = distorting(lens) ? distorted(lens.distortion, plane * image_to_view_axis) * image_to_view_axis : plane;
            return present(from_window(lens, window, point), view.z < 0.0F);
        }
        case metal_projection_code_orthographic:
            return present(from_window(lens, window, view.xy), view.z < 0.0F);
        case metal_projection_code_equirectangular: {
            const float3 forward = heading();
            const float horizontal = metal::length(forward.xz);
            const float longitude = horizontal > 0.0F ? metal::precise::atan2(forward.x, -forward.z) : 0.0F;
            const float latitude = metal::precise::atan2(forward.y, horizontal);
            return metal::fma(float2(longitude, latitude), float2(0.5F * M_1_PI_F, -M_1_PI_F), float2(0.5F)) * extent_of(lens);
        }
        case metal_projection_code_cylindrical: {
            const float3 forward = heading();
            const float radius = metal::length(forward.xz);
            return radius > 0.0F ? from_window(lens, window, float2(metal::precise::atan2(forward.x, -forward.z), forward.y / radius)) : float2(NAN);
        }
        case metal_projection_code_equidistant:
            return fisheye([](const float angle) { return angle; }, true);
        case metal_projection_code_equisolid:
            return fisheye([](const float angle) { return metal::sin(angle); }, true);
        case metal_projection_code_stereographic:
            return fisheye([](const float angle) { return metal::tan(angle); }, false);
        case metal_projection_code_panini:
            return panini();
        }
    };
    return present(view) && metal::any(view != 0.0F) ? pixel() : float2(NAN);
}

static inline auto view_depth(const metal_projection_parameters lens, const float3 view) -> float {
    const bool planar = lens.kind == metal_projection_code_rectilinear || lens.kind == metal_projection_code_fitted || lens.kind == metal_projection_code_orthographic;
    return planar ? -view.z : metal::length(view);
}

static inline auto ray(const metal_projection_parameters lens, const Window window, const float2 pixel) -> Ray {
    return {lens.kind == metal_projection_code_orthographic ? float3(to_window(lens, window, pixel), 0.0F) : float3(0.0F), direction(lens, window, pixel)};
}

static inline auto projected(const metal_projection_parameters lens, const Window window, const float3 view) -> Projected { return {located(lens, window, view), view_depth(lens, view)}; }

static inline auto projection_point(const metal_projection_parameters lens, const float2 pixel, const float depth) -> float3 {
    const Ray traced = ray(lens, window_of(lens), pixel);
    return traced.origin + traced.direction * (depth / view_depth(lens, traced.direction));
}

[[gnu::always_inline]] static inline auto reprojected(
    const metal_projection_parameters output, const Window from, const metal_projection_parameters input, const Window into, const metal_packed_quaternion turn, const float2 pixel) -> float2 {
    return located(input, into, rotated(turn, direction(output, from, pixel)));
}

static inline auto illumination(const metal_projection_parameters lens, const float2 pixel) -> float {
    const float3 heading = direction(lens, window_of(lens), pixel);
    return present(relative_illumination(heading.z * heading.z, metal::length_squared(heading.xy)), present(heading));
}

// --- [CAMERAS]

static inline auto surface_depth(const float distance) -> bool { return distance > 0.0F && distance < depth_background_limit; }

[[gnu::always_inline]] static inline auto world_point(const metal_camera_parameters camera, const float2 pixel, const float depth) -> float3 {
    return (transform(camera.view_to_world) * float4(projection_point(camera.lens, pixel, depth), 1.0F)).xyz;
}

[[gnu::always_inline]] static inline auto world_ray(const metal_camera_parameters camera, const float2 pixel) -> Ray {
    const metal::float4x4 placed = transform(camera.view_to_world);
    const Ray view = ray(camera.lens, window_of(camera.lens), pixel);
    return {(placed * float4(view.origin, 1.0F)).xyz, safe_normalize((placed * float4(view.direction, 0.0F)).xyz)};
}

[[gnu::always_inline]] static inline auto camera_pixel(const metal_camera_parameters camera, const float4 world) -> Projected {
    const metal::float4x4 placed = transform(camera.view_to_world);
    const float3 offset = world.xyz - world.w * placed[3].xyz;
    return projected(camera.lens, window_of(camera.lens), offset * metal::float3x3(placed[0].xyz, placed[1].xyz, placed[2].xyz));
}

[[gnu::always_inline]] static inline auto distant(const metal_camera_parameters camera, const float3 heading) -> Projected {
    return {present(camera_pixel(camera, float4(heading, 0.0F)).point, camera.lens.kind != metal_projection_code_orthographic), INFINITY};
}

[[gnu::always_inline]] static inline auto world_point(const metal_depth_view view, const float2 pixel, const float depth) -> float3 {
    return world_point(view.camera, pixel - float2(view.jitter), depth);
}

[[gnu::always_inline]] static inline auto camera_pixel(const metal_depth_view view, const float4 world) -> Projected {
    const Projected steady = camera_pixel(view.camera, world);
    return {steady.point + float2(view.jitter), steady.depth};
}
#endif
