#include "graphics/effects/viewport_operations.h"
#include "graphics/shading/fields.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Splat_ellipse {
    float2 major;
    float2 minor;
    float coverage;
};

struct Splat_projection {
    float4 clip;
    float4 axes;
    float4 color;
};

static_assert(sizeof(Splat_projection) == 48U);

struct Splat_vertex {
    float4 position [[position]];
    float2 gaussian [[center_no_perspective]];
    float4 color [[flat]];
    float rest [[flat]];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto splat_ellipse(const metal::float4x4 projection, const float4 clip, const metal::float3x3 axes, const float2 size, const float variance_floor) -> Splat_ellipse {
    const float2 ndc = clip.xy / clip.w;
    const auto column = [&](const float3 axis) {
        const float4 stretch = projection * float4(axis, 0.0F);
        return (stretch.xy - ndc * stretch.w) * size * float2(0.5F, -0.5F) / clip.w;
    };
    const float2 p = column(axes[0]);
    const float2 q = column(axes[1]);
    const float2 r = column(axes[2]);
    const float2 magnitude = metal::max(metal::abs(p), metal::max(metal::abs(q), metal::abs(r)));
    const float scale = metal::max(metal::max(magnitude.x, magnitude.y), FLT_MIN);
    const float3 horizontal = float3(p.x, q.x, r.x) / scale;
    const float3 vertical = float3(p.y, q.y, r.y) / scale;
    const float2 lengths(metal::length_squared(horizontal), metal::length_squared(vertical));
    const float covariance = metal::dot(horizontal, vertical);
    const float skew = 0.5F * (lengths.x - lengths.y);
    const float spread = metal::fast::length(float2(skew, covariance));
    const float turn = spread > 0.0F ? skew / spread : 1.0F;
    const float2 heading = metal::fast::sqrt(metal::saturate(0.5F + 0.5F * float2(turn, -turn))) * float2(1.0F, covariance < 0.0F ? -1.0F : 1.0F);
    const float major = metal::fast::sqrt(0.5F * (lengths.x + lengths.y) + spread);
    const float2 radii = float2(major, metal::fast::length(metal::cross(horizontal, vertical)) / metal::max(major, FLT_MIN)) * scale;
    const float2 filtered = metal::fast::sqrt(radii * radii + variance_floor);
    const float2 coverage = radii / metal::max(filtered, FLT_MIN);
    return {heading * filtered.x, float2(-heading.y, heading.x) * filtered.y, coverage.x * coverage.y};
}

static inline auto spherical_color(const device packed_half3* const coefficients, const float3 direction, const uint degree) -> float3 {
    const auto at = [&](const uint index, const float weight) { return 0.5F * metal::sqrt(weight * M_1_PI_F) * float3(coefficients[index]); };
    const float x = direction.x;
    const float y = direction.y;
    const float z = direction.z;
    const float3 squares = direction * direction;
    const float around = squares.x - squares.y;
    const auto band_1 = [&] { return -y * at(1U, 3.0F) + z * at(2U, 3.0F) - x * at(3U, 3.0F); };
    const auto band_2 = [&] {
        return x * y * at(4U, 15.0F) - y * z * at(5U, 15.0F) + (3.0F * squares.z - 1.0F) * at(6U, 5.0F / 4.0F) - x * z * at(7U, 15.0F) + around * at(8U, 15.0F / 4.0F);
    };
    const auto band_3 = [&] {
        const float ringed = 5.0F * squares.z - 1.0F;
        return -y * (3.0F * squares.x - squares.y) * at(9U, 35.0F / 8.0F) + x * y * z * at(10U, 105.0F) - y * ringed * at(11U, 21.0F / 8.0F) + z * (ringed - 2.0F) * at(12U, 7.0F / 4.0F)
               - x * ringed * at(13U, 21.0F / 8.0F) + z * around * at(14U, 105.0F / 4.0F) - x * (squares.x - 3.0F * squares.y) * at(15U, 35.0F / 8.0F);
    };
    return metal::max(0.0F, 0.5F + at(0U, 1.0F) + (degree >= 1U ? band_1() : float3(0.0F)) + (degree >= 2U ? band_2() : float3(0.0F)) + (degree >= 3U ? band_3() : float3(0.0F)));
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void viewport_splat_keys(device uint2* keys [[buffer(0)]],
    const device shader_splat* splats [[buffer(1)]],
    const constant shader_splat_view& settings [[buffer(2)]],
    const device packed_half3* harmonics [[buffer(3)]],
    device Splat_projection* projections [[buffer(4)]],
    device metal::atomic_uint* draw [[buffer(5)]],
    const uint index [[thread_position_in_grid]]) {
    const viewport::View view = viewport::View::from(settings.camera);
    const uint degree = settings.degree;
    const float2 extent = extent_of(settings.camera.camera.lens);
    const auto project_splat = [&]() {
        const shader_splat splat = splats[index];
        const float3 center(splat.center);
        const float4 clip = view.projection * float4(center, 1.0F);
        const float depth = view.distance(center);
        const bool alive = splat.opacity > 0.0F && present(center) && present(clip) && metal::isfinite(depth) && metal::all(center >= settings.lower) && metal::all(center <= settings.upper)
                           && clip.w > 0.0F && clip.z >= 0.0F && clip.z <= clip.w && depth > 0.0F;
        const auto seen = [&]() {
            const auto [major, minor, coverage] = splat_ellipse(view.projection, clip, metal::float3x3(float3(splat.axes[0]), float3(splat.axes[1]), float3(splat.axes[2])), extent, settings.variance);
            const float2 reach = float2(2.0F, -2.0F) * settings.support * clip.w / extent;
            const float4 axes(major * reach, minor * reach);
            const bool onscreen = present(axes) && metal::all(metal::abs(clip.xy) <= clip.w + metal::abs(axes.xy) + metal::abs(axes.zw));
            const auto record = [&, strength = splat.opacity * coverage]() {
                const float3 direction = view.ray(shading::ndc_to_pixel(clip.xy / clip.w, extent)).direction;
                const ulong first = ulong(index) * (degree + 1U) * (degree + 1U);
                const float3 radiance = spherical_color(harmonics + first, direction, degree);
                projections[index] = {clip, axes, float4(metal::select(float3(0.0F), radiance, metal::isfinite(radiance)), strength)};
                return as_type<uint>(depth);
            };
            return onscreen && coverage > 0.0F ? record() : 0U;
        };
        return alive ? seen() : 0U;
    };
    const uint key = index < settings.count ? project_splat() : 0U;
    const uint living = metal::simd_sum(uint(key > 0U));
    keys[index] = uint2(key, index);
    each(Steps<1U>(uint(metal::simd_is_first() && living > 0U)), [&](const uint) { metal::atomic_fetch_add_explicit(draw + 1U, living, metal::memory_order_relaxed); });
}

[[vertex]] Splat_vertex viewport_splat_vertex(const uint index [[vertex_id]],
    const uint instance [[instance_id]],
    const constant shader_splat_view& settings [[buffer(0)]],
    const device Splat_projection* projections [[buffer(1)]],
    const device uint2* order [[buffer(2)]]) {
    const device Splat_projection& splat = projections[order[instance].y];
    const float rest = metal::exp(-0.5F * settings.support * settings.support);
    const float2 corner = float2(float(index & 1U), float((index >> 1U) & 1U)) * 2.0F - 1.0F;
    return {splat.clip + float4(corner.x * splat.axes.xy + corner.y * splat.axes.zw, 0.0F, 0.0F), settings.support * corner, float4(splat.color.rgb, splat.color.a / (1.0F - rest)), rest};
}

[[fragment]] float4 viewport_splat_fragment(const Splat_vertex in [[stage_in]], const constant shader_splat_view& settings [[buffer(0)]]) {
    const float r2 = metal::length_squared(in.gaussian);
    const auto shaded = [&] { return shading::with_coverage(float4(in.color.rgb, 1.0F), in.color.a * metal::max(metal::exp(-0.5F * r2) - in.rest, 0.0F)); };
    return r2 < settings.support * settings.support ? shaded() : float4(0.0F);
}
