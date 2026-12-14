#include "viewport/viewport.h"

using namespace viewport;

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

static inline auto splat_ellipse(const float4x4 projection, const float4 clip, const float3x3 axes, const float2 size, const float variance_floor) -> Splat_ellipse {
    const float2 ndc = clip.xy / clip.w;
    const auto column = [&](const float3 axis) {
        const float4 stretch = projection * float4(axis, 0.0F);
        return (stretch.xy - ndc * stretch.w) * size * float2(0.5F, -0.5F) / clip.w;
    };
    const float2 p = column(axes[0]);
    const float2 q = column(axes[1]);
    const float2 r = column(axes[2]);
    const float2 magnitude = max(abs(p), max(abs(q), abs(r)));
    const float scale = max(max(magnitude.x, magnitude.y), FLT_MIN);
    const float3 horizontal = float3(p.x, q.x, r.x) / scale;
    const float3 vertical = float3(p.y, q.y, r.y) / scale;
    const float2 lengths(length_squared(horizontal), length_squared(vertical));
    const float covariance = dot(horizontal, vertical);
    const float skew = 0.5F * (lengths.x - lengths.y);
    const float spread = fast::length(float2(skew, covariance));
    const float turn = spread > 0.0F ? skew / spread : 1.0F;
    const float2 heading = fast::sqrt(saturate(0.5F + 0.5F * float2(turn, -turn))) * float2(1.0F, covariance < 0.0F ? -1.0F : 1.0F);
    const float major = fast::sqrt(0.5F * (lengths.x + lengths.y) + spread);
    const float2 radii = float2(major, fast::length(cross(horizontal, vertical)) / max(major, FLT_MIN)) * scale;
    const float2 filtered = fast::sqrt(radii * radii + variance_floor);
    const float2 coverage = radii / max(filtered, FLT_MIN);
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
    return max(0.0F, 0.5F + 0.282094792F * coefficients[0].rgb + (degree >= 1U ? band_1() : float3(0.0F)) + (degree >= 2U ? band_2() : float3(0.0F)) + (degree >= 3U ? band_3() : float3(0.0F)));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void viewport_splat_keys(device uint2* keys [[buffer(0)]],
    const device float4* splats [[buffer(1)]],
    const constant float4* settings [[buffer(2)]],
    const device float4* harmonics [[buffer(3)]],
    device Splat_projection* projections [[buffer(4)]],
    device atomic_uint* draw [[buffer(5)]],
    const uint index [[thread_position_in_grid]]) {
    const Camera view = camera(settings);
    const uint count = as_type<uint>(settings[10].x);
    const uint degree = as_type<uint>(settings[10].y);
    const float4 extent = settings[13];
    const device float4* const entry = splats + 4U * index;
    const auto project_splat = [&]() {
        const float4 center = entry[0];
        const float4 clip = view.projection * float4(center.xyz, 1.0F);
        const float depth = view_depth(view, center.xyz);
        const bool alive = center.w > 0.0F && all(center.xyz >= settings[11].xyz) && all(center.xyz <= settings[12].xyz) && clip.w > 0.0F && clip.z >= 0.0F && clip.z <= clip.w && depth > 0.0F;
        const auto seen = [&]() {
            const auto [major, minor, coverage] = splat_ellipse(view.projection, clip, float3x3(entry[1].xyz, entry[2].xyz, entry[3].xyz), extent.xy, extent.w);
            const float2 reach = float2(2.0F, -2.0F) * extent.z * clip.w / extent.xy;
            const float4 axes(major * reach, minor * reach);
            const bool onscreen = all(abs(clip.xy) <= clip.w + abs(axes.xy) + abs(axes.zw));
            const auto record = [&, strength = center.w * coverage]() {
                const float3 direction = view_ray(view, uint2(extent.xy), ndc_to_pixel(clip.xy / clip.w, extent.xy)).direction;
                projections[index] = {clip, axes, float4(spherical_color(harmonics + index * (degree + 1U) * (degree + 1U), direction, degree), strength)};
                return as_type<uint>(depth);
            };
            return onscreen ? record() : 0U;
        };
        return alive ? seen() : 0U;
    };
    const uint key = index < count ? project_splat() : 0U;
    const uint living = simd_sum(uint(key > 0U));
    static_cast<void>(simd_is_first() ? atomic_fetch_add_explicit(draw + 1U, living, memory_order_relaxed) : 0U);
    keys[index] = uint2(key, index);
}

[[vertex]] Splat_vertex viewport_splat_vertex(const uint index [[vertex_id]],
    const uint instance [[instance_id]],
    const constant float4* settings [[buffer(0)]],
    const device Splat_projection* projections [[buffer(1)]],
    const device uint2* order [[buffer(2)]]) {
    const device Splat_projection& splat = projections[order[instance].y];
    const float2 corner = float2(float(index & 1U), float((index >> 1U) & 1U)) * 2.0F - 1.0F;
    return {splat.clip + float4(corner.x * splat.axes.xy + corner.y * splat.axes.zw, 0.0F, 0.0F), settings[13].z * corner, splat.color};
}

[[fragment]] float4 viewport_splat_fragment(const Splat_vertex in [[stage_in]], const texture2d<float, access::read> opaque [[texture(0)]], const constant float4* settings [[buffer(0)]]) {
    const float4 world = opaque.read(uint2(in.position.xy));
    const float rim = fast::exp(-0.5F * settings[13].z * settings[13].z);
    const float alpha = in.color.a * max(0.0F, (fast::exp(-0.5F * length_squared(in.gaussian)) - rim) / (1.0F - rim));
    return with_coverage(float4(in.color.rgb, 1.0F), in.position.z <= scene_depth(load_matrix(settings), world) ? alpha : 0.0F);
}
