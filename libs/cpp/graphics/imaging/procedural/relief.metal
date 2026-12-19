#include <metal_stdlib>

#include "graphics/effects/surface.h"
#include "graphics/imaging/grid.h"
#include "graphics/imaging/procedural/relief.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/sampling.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto relief_normal(const float3 homogeneous) -> float3 {
    const float3 magnitude = metal::abs(homogeneous);
    const float scale = metal::max3(magnitude.x, magnitude.y, magnitude.z);
    return scale > 0.0F && present(homogeneous) ? safe_normalize(homogeneous / scale) : float3(0.0F, 0.0F, 1.0F);
}

inline auto glass_pixel(const Surface_parameters surface, const uint2 position, const float2 extent) -> float3 {
    const float span = 1.0F / (metal::min(extent.x, extent.y) * surface.scale);
    return float3(pixel_offset(position, extent) * span, span);
}

inline auto block_profile(const float2 at, const float span) -> float2 {
    const auto local = [](const float2 point) { return 2.0F * metal::fract(point) - 1.0F; };
    const auto quartic = [](const float2 x) { return (x * x) * (x * x); };
    const auto primitive = [&](const float2 point) {
        const float2 x = local(point);
        return 0.1F * x * (1.0F - quartic(x));
    };
    return span >= metal::sqrt(FLT_EPSILON) ? 0.8F + (primitive(at + 0.5F * span) - primitive(at - 0.5F * span)) / span : 1.0F - quartic(local(at));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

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
    const float2 slope = rise / (float2(parameters.texel_size) * metal::select(float2(2.0F), float2(1.0F), one_sided));
    output.write(float4(relief_normal(float3(slope, 1.0F)), 1.0F), position);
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
            const int2 extent = int2(texture_extent(positions));
            const auto sample = [&](const int2 at) {
                const auto joined = [&] {
                    const uint2 neighbor = uint2(at);
                    const float4 location = positions.read(neighbor);
                    const float height = heights.read(neighbor).r;
                    return location.w > 0.0F && present(location) && present(height) ? float4(location.xyz - point.xyz, height - center_height) : float4(0.0F);
                };
                const bool inside = metal::all(at >= 0) && metal::all(at < extent);
                return inside && connected(uint2(at)) ? joined() : float4(0.0F);
            };
            const auto step = [&](const int2 direction) {
                const float4 delta = sample(int2(pixel) + direction) - sample(int2(pixel) - direction);
                return float3(metal::dot(delta.xyz, tangent), metal::dot(delta.xyz, bitangent), delta.w);
            };
            const float3 across = step(int2(1, 0));
            const float3 down = step(int2(0, 1));
            const float2 spans = metal::max(metal::abs(float2(across.x, down.x)), metal::abs(float2(across.y, down.y)));
            const auto row = [](const float3 delta, const float span) { return span > FLT_MIN && present(delta) ? delta / span : float3(0.0F); };
            const float3 u = row(across, spans.x);
            const float3 v = row(down, spans.y);
            const float determinant = u.x * v.y - u.y * v.x;
            const auto solve = [&] {
                const float scale = metal::max3(1.0F, metal::abs(u.z), metal::abs(v.z));
                const float2 rises = float2(u.z, v.z) / scale;
                const float2 rotated = u.xy * rises.y - v.xy * rises.x;
                return float3(rotated.y, -rotated.x, determinant / scale) * (determinant < 0.0F ? -1.0F : 1.0F);
            };
            const float3 a = metal::any(u.xy != 0.0F) && (spans.x >= spans.y || metal::all(v.xy == 0.0F)) ? u : v;
            const float3 slope = metal::abs(determinant) > metal::sqrt(FLT_EPSILON) ? solve() : float3(-a.xy * a.z, metal::length_squared(a.xy));
            return float4(relief_normal(slope), metal::saturate(point.w));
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
    const auto axes_of = metal::transpose(spin);
    const float2 row0 = axes_of[0];
    const float2 row1 = axes_of[1];
    const metal_scatter_parameters scatter = parameters.elements;
    const float jitter = 1.0F - scatter.evenness;
    const auto read = varied_across(extent);
    const auto beaded = [&](const float4 held, const Scattered drop, const float2 offset, const Scatter_lattice) __attribute__((always_inline)) {
        const float radius = drop.size * (1.0F - parameters.variation * drop.draw.w);
        const float filtered_radius = metal::max(radius, pixel);
        const float2 local = spin * offset / filtered_radius;
        const float footprint = pixel / filtered_radius;
        const float width = metal::clamp(parameters.softness, footprint, 1.0F);
        const float distance = metal::fast::length(local);
        const float bead = 1.0F - metal::smoothstep(1.0F - width, 1.0F, distance);
        const float lag = metal::saturate(-local.y / length);
        const float taper = 1.0F - metal::smoothstep(0.0F, 1.0F, lag);
        const float trail = parameters.trails * taper * metal::smoothstep(0.0F, 1.0F, -local.y) * metal::saturate(1.0F - metal::abs(local.x) * 2.0F / metal::max(taper, footprint));
        const float alpha = metal::saturate(drop.share * drop.gain * metal::min(radius / pixel, 1.0F) * metal::max(bead, trail));
        const float dome = metal::fast::sqrt(metal::saturate(1.0F - distance * distance));
        const float2 shift = -(1.0F + parameters.lens) * side * offset * (1.0F + dome) * bead;
        return alpha > held.w ? float4(shift, trail * (1.0F - bead), alpha) : held;
    };
    const auto planned = [&](const int level) __attribute__((always_inline)) {
        const Scatter_lattice lattice = scatter_lattice(scatter, level);
        const float2 most = scatter_attribute_bound(scatter, lattice);
        const float max_size = metal::max(most.x, pixel);
        const float half_cell = 0.5F * jitter * lattice.cell;
        const float2 center = at + (0.5F * (length - 1.0F) * max_size) * row1;
        const float2 half_box = max_size * (metal::abs(row0) + 0.5F * (length + 1.0F) * metal::abs(row1));
        const float2 point = (center - lattice.origin) / lattice.cell - 0.5F;
        const float2 spread = half_box / lattice.cell + 0.5F * jitter;
        const int2 first = int2(metal::ceil(point - spread));
        const int2 last = int2(metal::floor(point + spread));
        const bool x_major = metal::abs(row1.x) >= metal::abs(row1.y);
        const float dm = x_major ? row1.x : row1.y;
        const float dn = x_major ? row1.y : row1.x;
        const bool steered = metal::abs(dm) > 1e-6F;
        const float across = steered ? (max_size + half_cell * (metal::abs(row0.x) + metal::abs(row0.y))) / (metal::abs(dm) * lattice.cell) + 1e-4F : 0.0F;
        const float4 axes = x_major ? float4(lattice.origin, at) : float4(lattice.origin.yx, at.yx);
        const int4 cells = x_major ? int4(first.x, last.x, first.y, last.y) : int4(first.y, last.y, first.x, last.x);
        return Scatter_band{axes, cells, lattice, steered ? dn / dm : 0.0F, across, max_size, x_major, length > 1.0F && steered};
    };
    const auto near = [&](const Scatter_band plan, const float2 site) __attribute__((always_inline)) {
        const float2 local = spin * (at - site);
        return metal::abs(local.x) <= plan.reach && local.y <= plan.reach && local.y >= -length * plan.reach;
    };
    output.write(scatter.levels == 0U || scatter.spacing <= 0.0F || scatter.density.value <= 0.0F
                     ? float4(0.0F)
                     : scatter_swept(scatter, at, pixel, read, float4(0.0F), planned, near, beaded, scatter_start(scatter), int(scatter.levels) - 1),
        position);
}

[[kernel]] void surface_blocks(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Surface_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float3 cell = glass_pixel(parameters, position, float2(texture_extent(output)));
    const float2 bevel = block_profile(cell.xy, cell.z);
    output.write(float4(0.0F, 0.0F, bevel.x * bevel.y, 1.0F), position);
}

[[kernel]] void surface_canvas(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Surface_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float3 cell = glass_pixel(parameters, position, float2(texture_extent(output)));
    const auto [across, down] = metal::fast::sinpi(2.0F * (cell.xy - metal::rint(cell.xy)));
    const float visible = safe_div(metal::sinpi(cell.z), M_PI_F * cell.z, 1.0F);
    output.write(float4(0.0F, 0.0F, 0.5F + 0.5F * across * down * visible * visible, 1.0F), position);
}

[[kernel]] void surface_frosted(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Surface_frosted_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float3 cell = glass_pixel(parameters.surface, position, float2(texture_extent(output)));
    const float level = fbm(cell.xy, parameters.octaves, branch(seeded(parameters.surface.seed), 2U), cell.z);
    output.write(float4(0.0F, 0.0F, 0.5F + 0.5F * level, 1.0F), position);
}

[[kernel]] void surface_tiny_lens(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Surface_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float3 cell = glass_pixel(parameters, position, float2(texture_extent(output)));
    const auto lens = [&](const float2 offset) {
        const float2 centered = 2.0F * metal::fract(cell.xy + offset) - 1.0F;
        return metal::fast::sqrt(metal::max(0.0F, 1.0F - metal::length_squared(centered)));
    };
    const auto filtered = [&] {
        const float tap = 0.5F * cell.z / metal::sqrt(3.0F);
        return 0.25F * (lens(float2(tap)) + lens(float2(tap, -tap)) + lens(float2(-tap, tap)) + lens(float2(-tap)));
    };
    const float mean = M_PI_F / 6.0F;
    const float height = cell.z >= 1.0F ? mean : metal::mix(filtered(), mean, metal::smoothstep(0.5F, 1.0F, cell.z));
    output.write(float4(0.0F, 0.0F, height, 1.0F), position);
}
