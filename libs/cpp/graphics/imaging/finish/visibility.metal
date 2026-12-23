#include <metal_stdlib>

#include "graphics/imaging/finish/reprojection.h"
#include "graphics/imaging/finish/visibility.h"
#include "graphics/imaging/grid.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/geometry.h"

#pragma METAL fp math_mode(safe)

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto shaded_color(const float4 color, const float coverage, const float occlusion) -> float4 {
    const float share = metal::saturate(coverage / translucency(color.a));
    return float4(color.rgb * metal::fma(-occlusion, share, 1.0F), color.a);
}

inline auto surface_normal(const metal::texture2d<float, metal::access::read> positions,
    const metal::texture2d<float, metal::access::read> normals,
    const uint has_normals,
    const uint2 p,
    const float3 center,
    const float3 facing) -> float3 {
    const float3 unit = sampled_normal(normals, p, has_normals != 0U);
    const auto derived = [&] {
        const float3 dx = shading::surface_delta(positions, p, center, int2(1, 0));
        const float3 dy = shading::surface_delta(positions, p, center, int2(0, 1));
        return safe_normalize(metal::cross(safe_normalize(dy), safe_normalize(dx)));
    };
    const float3 normal = metal::any(unit != 0.0F) ? unit : derived();
    return metal::all(normal == 0.0F) ? facing : metal::dot(normal, facing) < 0.0F ? -normal : normal;
}

inline auto horizon(const metal::texture2d<float, metal::access::read> positions,
    const float2 pixel,
    const float2 ray,
    const float3 center,
    const float3 normal,
    const float3 facing,
    const float2 reach,
    const float jitter,
    const uint steps) -> float {
    const uint2 extent = texture_extent(positions);

    struct Horizon {
        float cosine;
        uint2 texel;
    };

    return fold(0U, steps, 1U, Horizon{-1.0F, uint2(pixel)}, [&](const uint index, const Horizon held) {
        const float fraction = (float(index) + jitter) / float(steps);
        const float2 point = metal::fma(ray, float2(fraction * fraction), pixel);
        const auto sampled = [&] {
            const uint2 texel = uint2(point);
            const float4 hit = metal::any(texel != held.texel) ? positions.read(texel) : float4(0.0F);
            const float3 offset = hit.xyz - center;
            const auto angle = [&] {
                const float span = metal::length(offset);
                const float toward = metal::dot(facing, offset);
                const float near = metal::saturate((reach.x - span) / (0.40F * reach.x));
                const float inside = 1.0F - metal::smoothstep(0.5F * reach.y, reach.y, toward);
                const float cosine = metal::clamp(safe_div(toward, span, -1.0F), -1.0F, 1.0F);
                const float coverage = metal::saturate(hit.w) * near * inside;
                return metal::dot(normal, offset) > 0.01F * span ? metal::mix(-1.0F, cosine, coverage) : -1.0F;
            };
            return Horizon{covered_position(hit) ? metal::max(held.cosine, angle()) : held.cosine, texel};
        };
        return shading::inside_extent(point, extent) ? sampled() : held;
    }).cosine;
}

inline auto trace_shadow(const metal::texture2d<float, metal::access::read> positions,
    const Metric_camera camera,
    const uint2 origin,
    const shading::Ray_segment ray,
    const float2 bias_thickness,
    const uint steps,
    const float jitter) -> float {
    const uint2 extent = texture_extent(positions);
    const float bias = bias_thickness.x;
    const float thickness = bias_thickness.y;
    const bool straight = camera.lens.kind == metal_projection_code_orthographic || (camera.lens.kind == metal_projection_code_rectilinear && !distorting(camera.lens));
    const auto [entry, depth_at_entry] = projected(camera.lens, camera.window, ray.origin);
    const bool exits_once = straight && camera.covers(depth_at_entry) && shading::inside_extent(entry, extent);
    return fold(
        0U,
        steps,
        1U,
        float2(0.0F, 1.0F),
        [&](const uint index, const float2 held) {
            const float fraction = (float(index) + jitter) / float(steps);
            const Projected hit = projected(camera.lens, camera.window, metal::fma(ray.direction, float3(fraction), ray.origin));
            const bool visible = camera.covers(hit.depth) && shading::inside_extent(hit.point, extent);
            const uint2 pixel = visible ? uint2(hit.point) : origin;
            const float4 neighbor = metal::any(pixel != origin) ? positions.read(pixel) : float4(0.0F);
            const auto overlap = [&] {
                const float delta = (hit.depth - view_depth(camera.lens, camera.view(neighbor.xyz)) - bias) / thickness;
                const float slab = metal::smoothstep(0.0F, 0.2F, delta) * (1.0F - metal::smoothstep(0.65F, 1.0F, delta));
                return slab * (1.0F - metal::smoothstep(0.75F, 1.0F, fraction)) * metal::saturate(neighbor.w);
            };
            return float2(covered_position(neighbor) ? metal::max(held.x, overlap()) : held.x, float(visible || !exits_once));
        },
        [](const float2 held) { return held.x < 1.0F && held.y > 0.0F; })
        .x;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void render_occlusion(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const constant Render_occlusion& settings [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 p = grid_position(origin);
    const float4 center = positions.read(p);
    const auto shade = [&]() -> float4 {
        const float2 pixel = shading::sample_position(p);
        const uint2 size = texture_extent(positions);
        const Metric_camera camera = Metric_camera::from(settings.camera);
        const float3 facing = -camera.ray(size, pixel);
        const float3 normal = surface_normal(positions, normals, settings.has_normals, p, center.xyz, facing);
        const float depth = view_depth(camera.lens, camera.view(center.xyz));
        const float3 anchor = camera.point(size, pixel, depth);
        const float2 jitter = shading::random_pixel(p, settings.seed);
        const uint slices = settings.style.z > 0.0F ? uint(settings.style.w) : 0U;
        const float2 reach = settings.style.xy;
        const float2 integrated = fold(0U, slices, 1U, float2(0.0F), [&](const uint slice, const float2 total) {
            const float angle = (float(slice) + jitter.x) / float(slices);
            const float2 axis = float2(metal::fast::cospi(angle), metal::fast::sinpi(angle));
            const float3 step = camera.point(size, pixel + axis, depth) - anchor;
            const float3 along = safe_normalize(step - facing * metal::dot(step, facing));
            const float3 across = metal::cross(along, facing);
            const float3 projected = normal - across * metal::dot(normal, across);
            const float extent = metal::fast::length(projected);
            const float2 unit = safe_div(float2(metal::dot(projected, facing), metal::dot(projected, along)), float2(extent), float2(1.0F, 0.0F));
            const float tilt = metal::precise::atan2(unit.y, metal::max(unit.x, 0.0F));
            const float2 ray = metal::clamp(safe_div(reach.x, metal::fast::length(step)), 1.0F, metal::length(float2(size))) * axis;
            const auto sample = [&](const float2 toward) __attribute__((always_inline)) { return horizon(positions, pixel, toward, center.xyz, normal, facing, reach, jitter.y, settings.steps); };
            const float2 limit = tilt + metal::clamp(float2(1.0F, -1.0F) * metal::fast::acos(float2(sample(ray), sample(-ray))) - tilt, -M_PI_2_F, M_PI_2_F);
            const float2 arc = 0.25F * (unit.x + 2.0F * limit * unit.y - metal::fast::cos(2.0F * limit - tilt));
            return total + extent * float2(arc.x + arc.y, unit.x + tilt * unit.y);
        });
        const float visible = metal::saturate(safe_div(integrated.x, integrated.y, 1.0F));
        return float4(1.0F - metal::powr(visible, settings.style.z), normal);
    };
    const bool active = covered_position(center) && settings.steps > 0U && settings.style.x > 0.0F && settings.style.y > 0.0F && settings.style.w >= 1.0F;
    output.write(active ? shade() : float4(0.0F), p);
}

[[kernel]] void filter_occlusion(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> occlusion [[texture(1)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(2)]],
    const metal::texture2d<float, metal::access::read> source [[texture(3)]],
    const constant Filter_occlusion& filter [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 p = grid_position(origin);
    const float4 color = source.read(p);
    const float4 center = positions.read(p);
    const auto filtered = [&]() -> float {
        const float4 origin_coverage = occlusion.read(p);
        const float3 normal = origin_coverage.gba;
        constexpr uint side = 5U;
        constexpr int radius = int(side / 2U);
        const int stride = int(filter.stride);
        const uint2 size = texture_extent(positions);
        const float2 total = fold(0U, side * side, 2U, float2(0.0F), [&](const uint index, const float2 held) {
            const int2 delta = int2(index % side, index / side) - radius;
            const int2 point = int2(p) + delta * stride;
            const bool at_center = metal::all(point == int2(p));
            const bool inside = metal::all(point >= 0) && metal::all(uint2(point) < size);
            const float4 neighbor = at_center ? center : inside ? positions.read(uint2(point)) : float4(0.0F);
            const auto accumulated = [&] {
                const float spatial = gaussian_weight(float(delta.x * delta.x + delta.y * delta.y), 1.35F);
                const float spread = filter.smoothing > 0.0F ? gaussian_weight(metal::length_squared(neighbor.xyz - center.xyz), filter.smoothing) : 1.0F;
                const float4 coverage = at_center ? origin_coverage : occlusion.read(uint2(point));
                const bool normal_pair = metal::any(normal != 0.0F) && metal::any(coverage.gba != 0.0F);
                const float similar = normal_pair && filter.normal_power > 0.0F ? metal::powr(metal::saturate(metal::dot(coverage.gba, normal)), filter.normal_power) : 1.0F;
                return held + float2(coverage.r, 1.0F) * (metal::saturate(neighbor.w) * spatial * spread * similar);
            };
            return covered_position(neighbor) ? accumulated() : held;
        });
        return safe_div(total.x, total.y, origin_coverage.r);
    };
    const auto shaded = [&] {
        const float shade = metal::saturate(filter.stride > 0U ? filtered() : occlusion.read(p).r);
        return shaded_color(color, center.w, shade);
    };
    output.write(covered_position(center) ? shaded() : color, p);
}

[[kernel]] void render_shadow(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<float, metal::access::read> source [[texture(3)]],
    const constant Render_shadow& settings [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 p = grid_position(origin);
    const float4 color = source.read(p);
    const float4 world = positions.read(p);
    const auto shade = [&]() -> float4 {
        const Metric_camera camera = Metric_camera::from(settings.camera);
        const float3 facing = -camera.ray(texture_extent(positions), shading::sample_position(p));
        const float3 normal = surface_normal(positions, normals, settings.has_normals, p, world.xyz, facing);
        const float4 tracing = settings.tracing;
        const float3 start = camera.view(shading::lifted(world.xyz, normal, tracing.z));
        const float bias = metal::max(tracing.z, FLT_EPSILON * metal::length(start));
        const float2 jitter = shading::random_pixel(p, settings.seed ^ 0x53686164U);
        const auto sun = shading::basis(settings.sun.xyz);
        const float shadows = fold(0U, settings.samples, 1U, 0.0F, [&](const uint index, const float held) {
            const float2 random = shading::progressive_sample(index, jitter);
            const float3 direction = shading::cone_sample(sun, metal::mix(settings.sun.w, 1.0F, random.x), random.y);
            const float lit = metal::dot(direction, normal);
            const shading::Ray_segment ray{start, (direction * tracing.x) * camera.axes};
            const auto shadow = [&] { return metal::smoothstep(0.0F, 0.15F, lit) * trace_shadow(positions, camera, p, ray, float2(bias, tracing.y), settings.steps, random.y); };
            const float sample = metal::dot(direction, settings.up.xyz) > 0.0F && lit > 0.0F ? shadow() : 0.0F;
            return held + sample;
        });
        return shaded_color(color, world.w, tracing.w * shadows / float(settings.samples));
    };
    const bool active = covered_position(world) && metal::all(float2(settings.tracing.xy) > 0.0F) && settings.tracing.w > 0.0F && settings.steps > 0U && settings.samples > 0U;
    output.write(active ? shade() : color, p);
}
