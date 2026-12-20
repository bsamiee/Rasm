#include <metal_stdlib>

#include "coverage.h"
#include "graphics/effects/atmosphere.h"
#include "graphics/effects/ground_cover.h"
#include "graphics/shading/color.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Read, uint... Layer>
static inline auto weather_transmission(const Read read, metal::integer_sequence<uint, Layer...>) -> float {
    return (... * read(Layer));
}

template <typename Read>
[[gnu::always_inline]] static inline auto precipitation(
    const metal_scatter_parameters scatter, const float2 at, const float2 motion, const float pixel, constant shader_weather& weather, const Read read) -> float {
    const float length = metal::fast::length(motion);
    const float2 dir = length > 1e-6F ? motion / length : float2(0.0F, 1.0F);
    const float jitter = 1.0F - scatter.evenness;
    const auto trail = [&](const Scatter_lattice lattice) __attribute__((always_inline)) { return metal::min(length, lattice.cell * weather.trail_cells); };
    const auto opacity = [&](const float held, const Scattered drop, const float2 offset, const Scatter_lattice lattice) __attribute__((always_inline)) {
        const float streak_len = trail(lattice);
        const float width = metal::max(pixel, drop.size);
        const float resolved = metal::saturate(drop.size / width);
        const float along = metal::dot(offset, dir);
        const float clamped = metal::clamp(along, -streak_len, streak_len);
        const float2 delta = offset - dir * clamped;
        const float distance = metal::fast::length(delta);
        const bool streak = streak_len > width;
        const float head = streak ? metal::saturate(0.5F + 0.5F * clamped / streak_len) : 1.0F;
        const float tapered_width = width * metal::mix(weather.tail_width, 1.0F, head);
        const float radial = distance / metal::max(tapered_width, FLT_MIN);
        const float edge = weather.edge_softness > 0.0F ? 1.0F - metal::smoothstep(1.0F - weather.edge_softness, 1.0F, radial) : float(radial < 1.0F);
        const float profile = tapered_width > 0.0F && radial < 1.0F ? edge * metal::fast::exp(-1.2F * radial * radial) : 0.0F;
        const float streak_fade = streak ? metal::mix(weather.tail_opacity, weather.head_opacity, metal::fast::powr(head, weather.trail_falloff)) : 1.0F;
        const float coverage = profile * streak_fade * resolved * metal::mix(resolved, 0.82F, metal::saturate(streak_len / width));
        return held + (1.0F - held) * metal::saturate(drop.gain * drop.share * coverage);
    };
    const auto planned = [&](const int level) __attribute__((always_inline)) {
        const Scatter_lattice lattice = scatter_lattice(scatter, level);
        const float width = metal::max(scatter_attribute_bound(scatter, lattice).x, pixel);
        const float streak_len = trail(lattice);
        const float2 point = (at - lattice.origin) / lattice.cell - 0.5F;
        const float2 margin = (metal::abs(dir) * streak_len + width) / lattice.cell + 0.5F * jitter;
        const bool major_x = metal::abs(dir.x) >= metal::abs(dir.y);
        const int2 first = int2(metal::ceil(point - margin));
        const int2 last = int2(metal::floor(point + margin));
        const int2 major = major_x ? int2(first.x, last.x) : int2(first.y, last.y);
        const int2 minor = major_x ? int2(first.y, last.y) : int2(first.x, last.x);
        const float2 axis = major_x ? dir : dir.yx;
        const float2 origin = major_x ? lattice.origin : lattice.origin.yx;
        const float2 sample = major_x ? at : at.yx;
        const float box_pad = 0.5F * jitter * lattice.cell * (metal::abs(dir.x) + metal::abs(dir.y));
        const float band = (width + box_pad) / (metal::abs(axis.x) * lattice.cell) + metal::precise::sqrt(FLT_EPSILON);
        return Scatter_band{float4(origin, sample), int4(major, minor), lattice, axis.y / axis.x, band, width, major_x, streak_len > width};
    };
    const auto near = [&](const Scatter_band plan, const float2 site) __attribute__((always_inline)) {
        const float2 delta = site - at;
        return metal::abs(delta.x * dir.y - delta.y * dir.x) <= plan.reach && metal::abs(metal::dot(delta, dir)) <= trail(plan.lattice) + plan.reach;
    };
    return scatter.levels == 0U || scatter.spacing <= 0.0F || scatter.density.value <= 0.0F
               ? 0.0F
               : scatter_swept(scatter, at, 0.0F, read, 0.0F, planned, near, opacity, scatter_start(scatter), int(scatter.levels) - 1);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void weather_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> world [[texture(2)]],
    metal::texture2d<float, metal::access::read> rays [[texture(3)]],
    constant shader_weather& weather [[buffer(0)]],
    const uint2 at [[thread_position_in_grid]]) {
    const uint2 size(output.get_width(), output.get_height());
    const uint2 center = (size - 1U) / 2U;
    const float2 extent = float2(size);
    const float side = metal::min(extent.x, extent.y);
    const float3 forward = safe_normalize(rays.read(center).xyz);
    const float3 neighbor_x = safe_normalize(rays.read(metal::min(center + uint2(1U, 0U), size - 1U)).xyz);
    const float3 neighbor_y = safe_normalize(rays.read(metal::min(center + uint2(0U, 1U), size - 1U)).xyz);
    const float3 axis_x = neighbor_x - forward * metal::dot(neighbor_x, forward);
    const float3 axis_y = neighbor_y - forward * metal::dot(neighbor_y, forward);
    const float3 up = metal::abs(forward.y) < M_SQRT1_2_F ? float3(0.0F, 1.0F, 0.0F) : float3(0.0F, 0.0F, 1.0F);
    const float3 right = safe_normalize(metal::length_squared(axis_x) > 0.0F ? axis_x : metal::cross(up, forward));
    const float3 down = safe_normalize(metal::length_squared(axis_y) > 0.0F ? axis_y : metal::cross(right, forward));
    const float angle = metal::max(metal::fast::length(axis_x), metal::max(metal::fast::length(axis_y), 1.0F / side));
    const auto projected = [&](const float3 world_point) { return float2(metal::dot(world_point, right), metal::dot(world_point, down)); };
    const float3 direction = safe_normalize(rays.read(at).xyz);
    const float along = metal::dot(direction, forward);
    const float4 surface = world.read(at);
    const float far = surface.w > 0.0F ? metal::min(weather.view.y, metal::dot(surface.xyz - weather.camera, direction)) : weather.view.y;
    const float pitch = (weather.view.y - weather.view.x) / float(weather.layers);
    const float camera_depth = metal::dot(weather.camera, forward);
    const int first = int(metal::floor((camera_depth + weather.view.x * along) / pitch)) + 1;
    const float2 wind = projected(weather.wind);
    const float rate = weather.gust_rate >= 0.0F ? weather.gust_rate : metal::fast::length(wind) / pitch;
    const float now = weather.scatter.elements.time;
    const float2 half_travel = wind * (0.5F * weather.shutter);
    const float2 translation = wind * now - projected(weather.camera);
    const float excursion = weather.sway + weather.gusts * pitch / math_tau;
    const float phase_span = rate * weather.shutter;
    const float phase_origin = metal::fract(now * rate);
    const float tint = weather.tint.a;
    const float2 visible = float2(weather.view.x, far) * along;
    const auto layer_transmission = [&](const int plane, const float depth) __attribute__((noinline)) -> float {
        const float distance = depth / along;
        const uint key = branch(seeded(weather.scatter.elements.seed), as_type<uint>(plane));
        const float phase = 2.0F * metal::fract(phase_origin + unit_draws(int4(plane, 0, 0, 0), key).x);
        const float2 gust = excursion * float2(metal::fast::sinpi(phase - phase_span), metal::fast::sinpi(phase + phase_span));
        const float2 travel = translation + float2(0.5F * (gust.x + gust.y), 0.0F);
        const float2 trail = half_travel + float2(0.5F * (gust.y - gust.x), 0.0F);
        const float scale = 1.0F / (depth * angle * side);
        const float2 point = projected(direction) * (distance * scale);
        const metal_scatter_parameters elements = weather.scatter.elements;
        const shader_scatter scaled{
            .density = weather.scatter.density,
            .size = weather.scatter.size,
            .gain = weather.scatter.gain,
            .elements = {
                .density = elements.density,
                .size = {.coverage = elements.size.coverage, .value = elements.size.value * scale, .least = elements.size.least},
                .gain = elements.gain,
                .seed = {.seed = elements.seed.seed, .period = elements.seed.period, .stream = key},
                .spacing = elements.spacing * scale,
                .evenness = elements.evenness,
                .growth = elements.growth,
                .rise = elements.rise,
                .lifetime = elements.lifetime,
                .onset = elements.onset,
                .time = elements.time,
                .zoom = elements.zoom,
                .parallax = elements.parallax,
                .fade = elements.fade,
                .levels = elements.levels,
                .flying = elements.flying,
                .travel = packed_float2(travel * scale)
            }
        };
        const auto read = scatter_reader(scaled, {float4(0.0F, 0.0F, extent), float2(at) + 0.5F, 1.0F, metal_display_encoding_linear_srgb, {}}, [&](const float2 position) {
            return source.read(uint2(metal::clamp(position, 0.0F, extent - 1.0F)));
        });
        const float opacity = precipitation(scaled.elements, point, trail * scale, 0.65F / side, weather, read);
        const float edge = metal::saturate((depth - visible.x) / pitch) * metal::saturate((visible.y - depth) / pitch);
        return 1.0F - opacity * tint * edge;
    };
    const auto layer = [&](const uint index) __attribute__((always_inline)) -> float {
        const int plane = first + int(index);
        const float depth = float(plane) * pitch - camera_depth;
        return index < weather.layers && depth > visible.x && depth < visible.y ? layer_transmission(plane, depth) : 1.0F;
    };
    const auto transmission = [&] {
        const float particles = weather.scatter.elements.density.value > 0.0F && tint > 0.0F ? weather_transmission(layer, metal::make_integer_sequence<uint, shader_weather_maximum_layers>{}) : 1.0F;
        return particles * metal::fast::exp(-weather.haze * far);
    };
    const float held = along > 0.0F && far > 0.0F ? transmission() : 1.0F;
    output.write(source.read(at) * held + float4(weather.tint.rgb, 1.0F) * (1.0F - held), at);
}

[[kernel]] void snow_cover(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> positions [[texture(2)]],
    metal::texture2d<float, metal::access::read> normals [[texture(3)]],
    metal::texture2d<float, metal::access::read> exposure [[texture(4)]],
    constant shader_snow_cover& snow [[buffer(0)]],
    const uint2 at [[thread_position_in_grid]]) {
    const float4 base = source.read(at);
    const float4 point = positions.read(at);
    const float sky = metal::saturate(exposure.read(at).r);
    const float coverage = sky * metal::saturate(snow.tint.a) * snow.amount;
    const auto settled = [&] {
        const float3 normal = safe_normalize(normals.read(at).xyz);
        const float coarse = gradient_noise(point.xyz * snow.grain, snow.seed);
        const float erosion = gradient_noise(point.xyz * (3.0F * snow.grain), branch(snow.seed, 1U));
        const float up = normal.y;
        const float rim = (0.7F * coarse + 0.3F * erosion) * snow.erosion;
        const float elevation = metal::smoothstep(-snow.feather, snow.feather, point.y - snow.height + rim * snow.feather);
        const float slope = metal::smoothstep(snow.slope.x, snow.slope.y, up + rim);
        const float settle = elevation * slope * metal::saturate(up / snow.slope.x);
        const float3 perturbed = safe_normalize(normal + snow.relief * float3(coarse, 0.0F, erosion));
        const float diffuse = metal::saturate(metal::dot(perturbed, snow.light));
        const float lit = metal::saturate(sky * metal::mix(snow.sky_fill, 1.0F, diffuse));
        const float3 lighting = metal::mix(snow.sky * (1.0F - 0.55F * snow.shade), snow.sun, lit);
        const auto glints = [&] {
            constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_zero);
            const auto span = [&](const int2 axis) {
                const float4 before = positions.read(edge, int2(at), -axis);
                const float4 after = positions.read(edge, int2(at), axis);
                return metal::min(before.w > 0.0F ? metal::distance(before.xyz, point.xyz) : INFINITY, after.w > 0.0F ? metal::distance(after.xyz, point.xyz) : INFINITY);
            };
            const float frequency = snow.grain * snow.sparkle_scale;
            const float footprint = frequency * metal::max(span(int2(1, 0)), span(int2(0, 1)));
            const float resolved = 1.0F - metal::smoothstep(0.5F, 2.0F, footprint);
            const auto grain = [&] {
                const int3 cell = as_type<int3>(metal::floor(point.xyz * frequency));
                const float pick = unit_draws(int4(cell, 0), branch(snow.seed, 2U)).x;
                return metal::smoothstep(1.0F - snow.sparkle_density, 1.0F, pick);
            };
            const float average = 0.5F * snow.sparkle_density;
            return (resolved > 0.0F ? metal::mix(average, grain(), resolved) : average) * diffuse * sky * snow.sparkle;
        };
        const float sparkle = snow.sparkle > 0.0F && snow.sparkle_density > 0.0F && snow.sparkle_scale > 0.0F ? glints() : 0.0F;
        const float rim_weight = metal::smoothstep(0.0F, 0.45F, settle) * (1.0F - metal::smoothstep(0.45F, 0.92F, settle));
        const float shade = 1.0F - coverage * snow.occlusion * rim_weight;
        const float3 snow_rgb = (snow.tint.rgb * lighting + sparkle * snow.sun) * base.a;
        return float4(metal::mix(base.rgb, snow_rgb, coverage * settle) * shade, base.a);
    };
    output.write(point.w > 0.0F && coverage > 0.0F ? settled() : base, at);
}
