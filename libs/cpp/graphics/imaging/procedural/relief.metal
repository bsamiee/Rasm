#include <metal_stdlib>

#include "graphics/effects/surface.h"
#include "graphics/imaging/grid.h"
#include "graphics/imaging/procedural/relief.h"
#include "graphics/shading/aperture.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/sampling.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

inline auto relief_normal(const float3 homogeneous) -> float3 {
    const float3 magnitude = metal::abs(homogeneous);
    const float scale = metal::max3(magnitude.x, magnitude.y, magnitude.z);
    return scale > 0.0F && present(homogeneous) ? safe_normalize(homogeneous / scale) : float3(0.0F, 0.0F, 1.0F);
}

struct Height_fit {
    float3 metric;
    float2 response;

    auto determinant() const -> float { return metal::fma(metric.x, metric.z, -metric.y * metric.y); }

    auto full_rank(const float determinant) const -> bool { return determinant > FLT_EPSILON * (metric.x + metric.z) * (metric.x + metric.z); }

    auto added(const float2 offset, const float rise, const float coverage) const -> Height_fit {
        const float reach = metal::max(metal::abs(offset.x), metal::abs(offset.y));
        const float speed = reach > FLT_MIN ? rise / reach : INFINITY;
        const auto fitted = [&]() -> Height_fit {
            const float2 axis = offset / reach;
            const float weight = coverage / metal::length_squared(axis);
            return {metric + weight * float3(axis.x * axis, axis.y * axis.y), metal::fma(float2(weight * speed), axis, response)};
        };
        return present(speed) ? fitted() : *this;
    }

    auto normal() const -> float3 {
        const auto [xx, xy, yy] = metric;
        const float trace = xx + yy;
        const float det = determinant();
        const float scale = metal::max3(1.0F, metal::abs(response.x), metal::abs(response.y));
        const float2 gradient = -response / scale;
        const float3 solved(float2(yy, xx) * gradient - xy * gradient.yx, det / scale);
        const float3 projected(float2(xx, yy) * gradient + xy * gradient.yx, trace * trace / scale);
        return relief_normal(full_rank(det) ? solved : projected);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto glass_pixel(const Surface_parameters surface, const uint2 position, const float2 extent) -> float3 {
    const float span = (1.0F / metal::min(extent.x, extent.y)) / surface.scale;
    return float3(pixel_offset(position, extent) * span, span);
}

}

inline auto block_height(const float3 cell) -> float {
    const auto local = [](const float2 point) { return 2.0F * metal::fract(point) - 1.0F; };
    const auto quartic = [](const float2 x) { return (x * x) * (x * x); };
    const auto primitive = [&](const float2 point) {
        const float2 x = local(point);
        return 0.1F * x * (1.0F - quartic(x));
    };
    const float2 phase = cell.xy - metal::rint(cell.xy);
    const float tip = metal::fract(0.5F * cell.z);
    const float2 bevel = cell.z >= metal::sqrt(FLT_EPSILON) ? 0.8F + (primitive(phase + tip) - primitive(phase - tip)) / cell.z : 1.0F - quartic(local(phase));
    return bevel.x * bevel.y;
}

inline auto canvas_height(const float3 cell) -> float {
    const auto [across, down] = metal::fast::sinpi(2.0F * (cell.xy - metal::rint(cell.xy)));
    const float visible = safe_div(metal::sinpi(cell.z), M_PI_F * cell.z, 1.0F);
    return 0.5F + 0.5F * across * down * visible * visible;
}

inline auto lens_height(const float3 cell) -> float {
    const auto lens = [&](const float2 offset) {
        const float2 centered = 2.0F * metal::fract(cell.xy + offset) - 1.0F;
        return metal::fast::sqrt(metal::max(0.0F, 1.0F - metal::length_squared(centered)));
    };
    const auto filtered = [&] {
        constexpr float2 nodes(-0.7745966692F, 0.7745966692F);
        const float2 taps = nodes * (0.5F * cell.z);
        const auto row = [&](const float y) { return (5.0F * (lens(float2(taps.x, y)) + lens(float2(taps.y, y))) + 8.0F * lens(float2(0.0F, y))) / 18.0F; };
        return (5.0F * (row(taps.x) + row(taps.y)) + 8.0F * row(0.0F)) / 18.0F;
    };
    constexpr float mean = M_PI_F / 6.0F;
    return cell.z >= 1.0F ? mean : metal::mix(filtered(), mean, metal::smoothstep(0.5F, 1.0F, cell.z));
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void height_normals(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> heights [[texture(1)]], constant Height_normals& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const int2 at = int2(position);
    const int2 last = int2(texture_extent(heights)) - 1;
    const auto across = parameters.across;
    const auto down = parameters.down;
    const auto height = [&](const int2 offset) { return texel(heights, at + offset, across, down).r; };
    const float2 rise(height(int2(-1, 0)) - height(int2(1, 0)), height(int2(0, 1)) - height(int2(0, -1)));
    const bool2 one_sided = bool2(across == metal_wrap_mode_code_clamp, down == metal_wrap_mode_code_clamp) & ((at == 0) | (at == last));
    const float2 spacing = float2(parameters.texel_size);
    const float scale = metal::min3(spacing.x, spacing.y, 1.0F);
    const float2 slope = rise * (scale / spacing) * metal::select(float2(0.5F), float2(1.0F), one_sided);
    output.write(float4(relief_normal(float3(slope, scale)), 1.0F), position);
}

[[kernel]] void height_normals_projected(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> heights [[texture(1)]],
    metal::texture2d<float, metal::access::read> positions [[texture(2)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(3)]],
    metal::texture2d<float, metal::access::read> normals [[texture(4)]],
    metal::texture2d<float, metal::access::read> tangents [[texture(5)]]) {
    const uint2 pixel = grid_position();
    const float4 point = positions.read(pixel);
    const float4 flat(0.0F, 0.0F, 1.0F, 0.0F);
    const auto resolved = [&] {
        const float4 frame = tangents.read(pixel);
        const float3 normal = safe_normalize(normals.read(pixel).xyz);
        const float3 along = safe_normalize(frame.xyz);
        const float3 tangent_component = along - normal * metal::dot(along, normal);
        const float center_height = heights.read(pixel).r;
        const bool valid = present(normal) && present(frame) && present(center_height) && metal::any(normal != 0.0F) && metal::length_squared(tangent_component) > FLT_EPSILON && frame.w != 0.0F;
        const auto shaded = [&] {
            const float3 tangent = safe_normalize(tangent_component);
            const float3 bitangent = metal::cross(normal, tangent) * (frame.w < 0.0F ? -1.0F : 1.0F);
            const auto connected = same_chart(charts, pixel);
            const int2 center = int2(pixel);
            const int2 extent = int2(texture_extent(positions));
            const auto sample = [&](const int2 offset, const Height_fit fit) {
                const int2 at = center + offset;
                const auto joined = [&] {
                    const uint2 neighbor = uint2(at);
                    const float4 location = positions.read(neighbor);
                    const auto informed = [&] {
                        const float3 step = location.xyz - point.xyz;
                        return fit.added(float2(metal::dot(step, tangent), metal::dot(step, bitangent)), heights.read(neighbor).r - center_height, metal::saturate(location.w));
                    };
                    return location.w > 0.0F && present(location) ? informed() : fit;
                };
                const bool inside = metal::all(at >= 0) && metal::all(at < extent);
                return inside && connected(uint2(at)) ? joined() : fit;
            };
            const auto adjacent = [&](const uint tap, const Height_fit fit) {
                const int2 axis = tap < 2U ? int2(1, 0) : int2(0, 1);
                return sample((tap & 1U) != 0U ? axis : -axis, fit);
            };
            const auto diagonal = [&](const uint tap, const Height_fit fit) { return sample(2 * int2(uint2(tap & 1U, tap >> 1U)) - 1, fit); };
            const Height_fit cross = fold(0U, 4U, 1U, Height_fit{}, adjacent);
            const Height_fit fit = cross.full_rank(cross.determinant()) ? cross : fold(0U, 4U, 1U, cross, diagonal);
            return float4(fit.normal(), metal::saturate(point.w));
        };
        return valid ? shaded() : flat;
    };
    output.write(point.w > 0.0F && present(point) ? resolved() : flat, pixel);
}

[[kernel]] void surface_raindrops(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Surface_raindrops_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 extent = float2(texture_extent(output));
    const float side = metal::min(extent.x, extent.y);
    const float pixel = 1.0F / side;
    const float2 at = pixel_offset(position, extent) * pixel;
    const metal::float2x2 spin = rotation(parameters.direction + M_PI_2_F);
    const float length = parameters.trails > 0.0F ? metal::max(1.0F, parameters.length) : 1.0F;
    const auto axes = metal::transpose(spin);
    const metal_scatter_parameters scatter = parameters.elements;
    const float edge = M_SQRT1_2_F * pixel;
    const auto beaded = [&](const float4 held, const Scattered drop, const float2 offset, const Scatter_lattice) __attribute__((always_inline)) {
        const float radius = metal::max(0.0F, drop.size * (1.0F - parameters.variation * drop.draw.w));
        const float filtered_radius = metal::max(radius, pixel);
        const float2 local = spin * offset / filtered_radius;
        const float footprint = pixel / filtered_radius;
        const float width = metal::clamp(parameters.softness, footprint, 1.0F);
        const float distance = metal::fast::length(local);
        const float lag = metal::saturate(-local.y / length);
        const float taper = 1.0F - metal::smoothstep(0.0F, 1.0F, lag);
        const float trail = parameters.trails * taper * metal::smoothstep(0.0F, 1.0F, -local.y) * metal::saturate(1.0F - metal::abs(local.x) * 2.0F / metal::max(taper, footprint));
        const float ratio = radius / pixel;
        const float resolved = 1.0F - metal::smoothstep(1.0F - width, 1.0F, distance);
        const auto integrated = [&] {
            const float2 center = offset / pixel;
            const float coverage = iris_disc_mass(ratio, float4(center - 0.5F, center + 0.5F));
            return metal::mix(coverage, resolved, metal::smoothstep(0.5F, 1.0F, ratio));
        };
        const float bead = ratio < 1.0F ? integrated() : resolved;
        const float track = trail * metal::min(1.0F, ratio * ratio);
        const float alpha = metal::saturate(drop.share * drop.gain * metal::max(bead, track));
        const float dome = metal::fast::sqrt(metal::saturate(1.0F - distance * distance));
        const float2 shift = -(1.0F + parameters.lens) * side * offset * (1.0F + dome) * bead;
        return alpha > held.w ? float4(shift, track * (1.0F - bead), alpha) : held;
    };
    const auto planned = [&](const int level) __attribute__((always_inline)) {
        const Scatter_lattice lattice = scatter_lattice(scatter, level);
        const float radius = metal::max(scatter_attribute_bound(scatter, lattice).x, pixel);
        const float2 center = (0.5F * (length - 1.0F) * radius) * axes[1];
        const float2 half_box = radius * (metal::abs(axes[0]) + 0.5F * (length + 1.0F) * metal::abs(axes[1])) + edge;
        return scatter_window(lattice, at, float4(center - half_box, center + half_box), scatter_jitter(scatter), length > 1.0F ? axes[1] : float2(0.0F), radius + edge, radius);
    };
    const auto near = [&](const Scatter_band plan, const float2 site) __attribute__((always_inline)) {
        const float2 local = spin * (at - site);
        return metal::abs(local.x) <= plan.reach + edge && local.y <= plan.reach + edge && local.y >= -length * plan.reach - edge;
    };
    output.write(scatter_swept(scatter, at, 0.0F, varied_across(extent), float4(0.0F), planned, near, beaded, scatter_start(scatter), scatter_end(scatter)), position);
}

template <auto& Height>
[[kernel]] void surface_height(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Surface_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float3 cell = glass_pixel(parameters, position, float2(texture_extent(output)));
    output.write(float4(0.0F, 0.0F, Height(cell), 1.0F), position);
}

INSTANTIATE_KERNEL("surface_blocks", surface_height, block_height);
INSTANTIATE_KERNEL("surface_canvas", surface_height, canvas_height);
INSTANTIATE_KERNEL("surface_tiny_lens", surface_height, lens_height);

[[kernel]] void surface_frosted(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Surface_frosted_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float3 cell = glass_pixel(parameters.surface, position, float2(texture_extent(output)));
    const float level = fbm(cell.xy, parameters.octaves, branch(seeded(parameters.surface.seed), 2U), cell.z);
    output.write(float4(0.0F, 0.0F, 0.5F + 0.5F * level, 1.0F), position);
}
