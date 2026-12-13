#include "viewport/viewport.h"

using namespace viewport;

// --- [MODELS] --------------------------------------------------------------------------

struct Splat_vertex {
    float4 position [[position]];
    float2 gaussian [[center_no_perspective]];
    float4 color [[flat]];
};

struct Splat_ellipse {
    float2 radii;
    float2 heading;
    float coverage;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto splat_ellipse(const Camera view, const float4 clip, const float3x3 axes, const float2 size, const float variance_floor) -> Splat_ellipse {
    const float2 ndc = clip.xy / clip.w;
    const auto column = [&](const float3 axis) {
        const float4 stretch = view.projection * float4(axis, 0.0F);
        return (stretch.xy - ndc * stretch.w) * size * float2(0.5F, -0.5F) / clip.w;
    };
    const float2 p = column(axes[0]);
    const float2 q = column(axes[1]);
    const float2 r = column(axes[2]);
    const float2 magnitude = max(abs(p), max(abs(q), abs(r)));
    const float scale = max(max(magnitude.x, magnitude.y), FLT_MIN);
    const float3 horizontal = float3(p.x, q.x, r.x) / scale;
    const float3 vertical = float3(p.y, q.y, r.y) / scale;
    const float mean = 0.5F * (length_squared(horizontal) + length_squared(vertical));
    const float skew = 0.5F * (length_squared(horizontal) - length_squared(vertical));
    const float covariance = dot(horizontal, vertical);
    const float angle = 0.5F * precise::atan2(covariance, skew);
    const float major = fast::sqrt(mean + fast::length(float2(skew, covariance)));
    const float minor = length(cross(horizontal, vertical)) / max(major, FLT_MIN);
    const float2 radii = float2(major, minor) * scale;
    const float blur = fast::sqrt(variance_floor);
    const float2 filtered = float2(length(float2(radii.x, blur)), length(float2(radii.y, blur)));
    const float2 coverage = radii / max(filtered, FLT_MIN);
    return {filtered, bearing(angle), coverage.x * coverage.y};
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

[[kernel]] void viewport_splat_keys(
    device uint2* keys [[buffer(0)]], const device float4* splats [[buffer(1)]], const constant float4* settings [[buffer(2)]], const uint index [[thread_position_in_grid]]) {
    const Camera view = camera(settings);
    const uint count = as_type<uint>(settings[10].x);
    const auto depth_key = [&]() {
        const float4 point = splats[index * 4U];
        const float depth = view_depth(view, point.xyz);
        const float4 clip = view.projection * float4(point.xyz, 1.0F);
        const bool inside_crop = all(point.xyz >= settings[11].xyz) && all(point.xyz <= settings[12].xyz);
        const bool alive = point.w > 0.0F && inside_crop && clip.w > 0.0F && clip.z >= 0.0F && clip.z <= clip.w && depth > 0.0F;
        return alive ? as_type<uint>(depth) : 0U;
    };
    keys[index] = uint2(index < count ? depth_key() : 0U, index);
}

[[kernel]] void descending_key_sort(device uint2* keys [[buffer(0)]], const constant uint2& step [[buffer(1)]], const uint index [[thread_position_in_grid]]) {
    const uint low = (index & (step.x - 1U)) | ((index & ~(step.x - 1U)) << 1U);
    const uint high = low | step.x;
    const uint2 a = keys[low];
    const uint2 b = keys[high];
    const bool reversed = (low & step.y) != 0U;
    const bool smaller = a.x < b.x || (a.x == b.x && a.y > b.y);
    const bool exchange = smaller != reversed;
    keys[low] = exchange ? b : a;
    keys[high] = exchange ? a : b;
}

[[vertex]] Splat_vertex viewport_splat_vertex(const uint index [[vertex_id]],
    const uint instance [[instance_id]],
    const constant float4* settings [[buffer(0)]],
    const device float4* splats [[buffer(1)]],
    const device uint2* order [[buffer(2)]],
    const device float4* harmonics [[buffer(3)]]) {
    const uint2 record = order[instance];
    const auto project_splat = [&]() -> Splat_vertex {
        const Camera view = camera(settings);
        const uint degree = as_type<uint>(settings[10].y);
        const float2 size = settings[13].xy;
        const device float4* const entry = splats + 4U * record.y;
        const float4 center = entry[0];
        const float4 clip = view.projection * float4(center.xyz, 1.0F);
        const auto [radii, heading, coverage] = splat_ellipse(view, clip, float3x3(entry[1].xyz, entry[2].xyz, entry[3].xyz), size, settings[13].w);
        const float2 corner = settings[13].z * float2(float(index & 1U), float((index >> 1U) & 1U)) * 2.0F - settings[13].z;
        const float2 pixel = rotation(heading) * (corner * radii);
        const float4 position = float4(clip.xy + pixel * float2(2.0F, -2.0F) * clip.w / size, clip.zw);
        const float3 direction = view_ray(view, uint2(size), ndc_to_pixel(clip.xy / clip.w, size)).direction;
        const float3 color = spherical_color(harmonics + record.y * (degree + 1U) * (degree + 1U), direction, degree);
        return {position, corner, float4(color, center.w * coverage)};
    };
    return record.x > 0U ? project_splat() : Splat_vertex{float4(2.0F, 2.0F, 2.0F, 1.0F), float2(0.0F), float4(0.0F)};
}

[[fragment]] float4 viewport_splat_fragment(const Splat_vertex in [[stage_in]], const texture2d<float, access::read> opaque [[texture(0)]], const constant float4* settings [[buffer(0)]]) {
    const float4 world = opaque.read(uint2(in.position.xy));
    const float4 scene_clip = load_matrix(settings) * float4(world.xyz, 1.0F);
    const float distance = length_squared(in.gaussian);
    const float limit = settings[13].z * settings[13].z;
    const float alpha = in.color.a * max(0.0F, (fast::exp(-0.5F * distance) - fast::exp(-0.5F * limit)) / (1.0F - fast::exp(-0.5F * limit)));
    const bool visible = world.w <= 0.0F || in.position.z <= scene_clip.z / scene_clip.w;
    return with_coverage(float4(in.color.rgb, 1.0F), visible ? alpha : 0.0F);
}
