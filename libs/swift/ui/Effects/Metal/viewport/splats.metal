#include "graphics/effects/viewport_operations.h"
#include "graphics/shading/fields.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Splat_vertex {
    float4 position [[position]];
    float2 gaussian [[center_no_perspective]];
    float4 color [[flat]];
};

struct Splat_projection {
    float4 clip;
    float4 axes;
    float4 color;
};

struct Splat_ellipse {
    float2 major;
    float2 minor;
    float coverage;
};

static_assert(sizeof(Splat_projection) == 48U);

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

static inline auto spherical_color(const device float4* coefficients, const float3 direction, const uint degree) -> float3 {
    const float x = direction.x;
    const float y = direction.y;
    const float z = direction.z;
    const float xx = x * x;
    const float yy = y * y;
    const float zz = z * z;
    const auto band_1 = [&]() { return 0.488602512F * (-y * coefficients[1].rgb + z * coefficients[2].rgb - x * coefficients[3].rgb); };
    const auto band_2 = [&]() {
        return coefficients[4].rgb * (1.092548431F * x * y) + coefficients[5].rgb * (-1.092548431F * y * z) + coefficients[6].rgb * (0.315391565F * (3.0F * zz - 1.0F))
               + coefficients[7].rgb * (-1.092548431F * x * z) + coefficients[8].rgb * (0.546274215F * (xx - yy));
    };
    const auto band_3 = [&]() {
        return coefficients[9].rgb * (-0.590043590F * y * (3.0F * xx - yy)) + coefficients[10].rgb * (2.890611443F * x * y * z) + coefficients[11].rgb * (-0.457045800F * y * (5.0F * zz - 1.0F))
               + coefficients[12].rgb * (0.373176333F * z * (5.0F * zz - 3.0F)) + coefficients[13].rgb * (-0.457045800F * x * (5.0F * zz - 1.0F))
               + coefficients[14].rgb * (1.445305721F * z * (xx - yy)) + coefficients[15].rgb * (-0.590043590F * x * (xx - 3.0F * yy));
    };
    return metal::max(0.0F, 0.5F + 0.282094792F * coefficients[0].rgb + (degree >= 1U ? band_1() : float3(0.0F)) + (degree >= 2U ? band_2() : float3(0.0F)) + (degree >= 3U ? band_3() : float3(0.0F)));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void viewport_splat_keys(device uint2* keys [[buffer(0)]],
    const device float4* splats [[buffer(1)]],
    const constant shader_splat_view& settings [[buffer(2)]],
    const device float4* harmonics [[buffer(3)]],
    device Splat_projection* projections [[buffer(4)]],
    device metal::atomic_uint* draw [[buffer(5)]],
    const uint index [[thread_position_in_grid]]) {
    const shader_view_camera view = settings.camera;
    const uint count = settings.counts.x;
    const uint degree = settings.counts.y;
    const float4 extent = settings.extent;
    const auto project_splat = [&]() {
        const device float4* const entry = splats + 4UL * index;
        const float4 center = entry[0];
        const float4 clip = view.projection * float4(center.xyz, 1.0F);
        const float depth = viewport::view_depth(view, center.xyz);
        const bool alive = center.w > 0.0F && present(center) && present(clip) && metal::isfinite(depth) && metal::all(center.xyz >= settings.lower.xyz) && metal::all(center.xyz <= settings.upper.xyz)
                           && clip.w > 0.0F && clip.z >= 0.0F && clip.z <= clip.w && depth > 0.0F;
        const auto seen = [&]() {
            const auto [major, minor, coverage] = splat_ellipse(view.projection, clip, metal::float3x3(entry[1].xyz, entry[2].xyz, entry[3].xyz), extent.xy, extent.w);
            const float2 reach = float2(2.0F, -2.0F) * extent.z * clip.w / extent.xy;
            const float4 axes(major * reach, minor * reach);
            const bool onscreen = present(axes) && metal::all(metal::abs(clip.xy) <= clip.w + metal::abs(axes.xy) + metal::abs(axes.zw));
            const auto record = [&, strength = center.w * coverage]() {
                const float3 direction = viewport::view_ray(view, uint2(extent.xy), shading::ndc_to_pixel(clip.xy / clip.w, extent.xy)).direction;
                const ulong first = ulong(index) * (degree + 1U) * (degree + 1U);
                const float3 radiance = spherical_color(harmonics + first, direction, degree);
                projections[index] = {clip, axes, float4(metal::select(float3(0.0F), radiance, metal::isfinite(radiance)), strength)};
                return as_type<uint>(depth);
            };
            return onscreen && coverage > 0.0F ? record() : 0U;
        };
        return alive ? seen() : 0U;
    };
    const uint key = index < count ? project_splat() : 0U;
    const uint living = metal::simd_sum(uint(key > 0U));
    keys[index] = uint2(key, index);
    each(0U, uint(metal::simd_is_first() && living > 0U), 1U, [&](const uint) { metal::atomic_fetch_add_explicit(draw + 1U, living, metal::memory_order_relaxed); });
}

[[vertex]] Splat_vertex viewport_splat_vertex(const uint index [[vertex_id]],
    const uint instance [[instance_id]],
    const constant shader_splat_view& settings [[buffer(0)]],
    const device Splat_projection* projections [[buffer(1)]],
    const device uint2* order [[buffer(2)]]) {
    const device Splat_projection& splat = projections[order[instance].y];
    const float2 corner = float2(float(index & 1U), float((index >> 1U) & 1U)) * 2.0F - 1.0F;
    return {splat.clip + float4(corner.x * splat.axes.xy + corner.y * splat.axes.zw, 0.0F, 0.0F), settings.extent.z * corner, splat.color};
}

[[fragment]] float4 viewport_splat_fragment(
    const Splat_vertex in [[stage_in]], const metal::texture2d<float, metal::access::read> opaque [[texture(0)]], const constant shader_splat_view& settings [[buffer(0)]]) {
    const float r2 = metal::length_squared(in.gaussian);
    const float limit2 = settings.extent.z * settings.extent.z;
    const bool visible = r2 < limit2 && in.position.z <= shading::scene_depth(settings.camera.projection, opaque.read(uint2(in.position.xy)));
    const auto shaded = [&] {
        const float profile = metal::fast::exp(-0.5F * r2) * optical_coverage(0.5F * (limit2 - r2)) / optical_coverage(0.5F * limit2);
        return shading::with_coverage(float4(in.color.rgb, 1.0F), in.color.a * profile);
    };
    return visible ? shaded() : float4(0.0F);
}
