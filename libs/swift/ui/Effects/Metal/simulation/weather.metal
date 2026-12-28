#include <metal_stdlib>

#include "graphics/effects/effect.h"
#include "graphics/effects/environment/precipitation.h"
#include "graphics/effects/ground_cover.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/primitives.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void weather_plan(metal::texture2d<float, metal::access::read> rays [[texture(0)]],
    constant shader_weather& weather [[buffer(0)]],
    device shader_weather_frame& frame [[buffer(1)]],
    device shader_weather_plane* const planes [[buffer(2)]],
    const uint index [[thread_position_in_grid]],
    const uint count [[threads_per_grid]]) {
    const uint2 size(rays.get_width(), rays.get_height());
    const auto ray = [&](const uint2 step) { return safe_normalize(rays.read(metal::min((size - 1U) / 2U + step, size - 1U)).xyz); };
    const float3 forward = ray(uint2(0U));
    const auto axis = [&](const uint2 step) { return ray(step) - forward * metal::dot(ray(step), forward); };
    const float3 axis_x = axis(uint2(1U, 0U));
    const float3 axis_y = axis(uint2(0U, 1U));
    const float3 up = metal::abs(forward.y) < M_SQRT1_2_F ? float3(0.0F, 1.0F, 0.0F) : float3(0.0F, 0.0F, 1.0F);
    const float3 right = safe_normalize(metal::length_squared(axis_x) > 0.0F ? axis_x : metal::cross(up, forward));
    const float3 down = safe_normalize(metal::length_squared(axis_y) > 0.0F ? axis_y : metal::cross(right, forward));
    const float angle = metal::max3(metal::fast::length(axis_x), metal::fast::length(axis_y), 1.0F / float(metal::min(size.x, size.y)));
    const metal::float3x3 axes(right, down, forward);
    const float3 camera = weather.camera * axes;
    const float2 wind = (weather.wind * axes).xy;
    const float pitch = (weather.farthest - weather.nearest) / float(weather.layers);
    const int first = int(metal::floor(camera.z / pitch)) + 1;
    const int plane = first + int(index);
    const uint key = branch(seeded(weather.elements.seed), as_type<uint>(plane));
    const float rate = weather.gust_rate >= 0.0F ? weather.gust_rate : metal::fast::length(wind) / pitch;
    const float now = weather.elements.time;
    const float phase = 2.0F * metal::fract(metal::fract(now * rate) + unit_draws(int4(plane, 0, 0, 0), key).x);
    const float span = rate * weather.shutter;
    const float excursion = weather.sway + weather.gusts * pitch / math_tau;
    const float2 gust = (0.5F * excursion) * float2(metal::fast::sinpi(phase - span), metal::fast::sinpi(phase + span));
    const float2 trail = wind * (0.5F * weather.shutter) + float2(gust.y - gust.x, 0.0F);
    const float2 travel = wind * now - camera.xy + float2(gust.x + gust.y, 0.0F);
    planes[index] = {packed_float2(trail), packed_float2(travel), key};
    each(Steps<1U>(uint(index == 0U)), [&](const uint) {
        const Scatter_population drops(weather.elements);
        const float cells = fold(Steps<metal_scatter_strata>(scatter_strata(drops.scatter)), 0.0F, [&](const uint stratum, const float held) {
            const Scatter_lattice lattice = scatter_lattice(drops.scatter, scatter_start(drops.scatter) + int(stratum));
            const float width = metal::max(scatter_attribute_bound(drops, lattice).x, 0.65F * angle * weather.farthest) / lattice.cell;
            const float length = metal::min((0.5F * weather.shutter * metal::length(wind) + excursion) / lattice.cell, weather.trail_cells);
            const float2 window = metal::min(float2(2.0F * (length + width) + 1.0F, 2.0F * (M_SQRT2_F * width + 1.0F)), float(metal_scatter_cells));
            return held + window.x * window.y;
        });
        const float whole = metal::max(float(shader_weather_most_visits) / (cells + float(scatter_strata(drops.scatter))), 1.0F);
        const float affordable = float(shader_weather_most_megacells) * 1e6F / (cells * float(size.x) * float(size.y));
        frame = {axes, camera.z, pitch, angle, first, count, uint(metal::min3(float(weather.layers), affordable, whole))};
    });
}

[[kernel]] void weather_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> world [[texture(2)]],
    metal::texture2d<float, metal::access::read> rays [[texture(3)]],
    constant shader_weather& weather [[buffer(0)]],
    const device shader_weather_frame& frame [[buffer(1)]],
    const device shader_weather_plane* const planes [[buffer(2)]],
    const uint2 at [[thread_position_in_grid]]) {
    const float3 direction = safe_normalize(rays.read(at).xyz);
    const float3 heading = direction * frame.axes;
    const float4 surface = world.read(at);
    const float far = surface.w > 0.0F ? metal::min(weather.farthest, metal::dot(surface.xyz - weather.camera, direction)) : weather.farthest;
    const auto transmission = [&] {
        const float2 extent(output.get_width(), output.get_height());
        const float2 visible = float2(weather.nearest, far) * heading.z;
        const int first = int(metal::floor((frame.depth + visible.x) / frame.pitch)) + 1;
        const auto color = [&](const float2 position) {
            constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
            return source.read(edge, int2(position));
        };
        const Scatter_population shape(weather.elements);
        const uint strata = scatter_strata(weather.elements);
        const shader_scatter fields{weather.density, weather.size, {}, {}, weather.elements};

        struct Sheet {
            Scatter_band plan;
            float2 point;
            float2 heading;
            float length;
            float footprint;
            float edge;
            uint field;
            uint index;
            uint count;

            auto pixel() const -> float { return 0.65F * footprint; }
        };

        struct Transmission {
            float passed;
            float covered;
            float edge;
            uint sheet;

            auto closed(const float tint) const -> float { return passed * (1.0F - covered * tint * edge); }
        };

        const auto trail = [&](const float length, const Scatter_lattice lattice) __attribute__((always_inline)) { return metal::min(length, lattice.cell * weather.trail_cells); };
        const auto opened = [&](const uint group) __attribute__((always_inline)) {
            const uint index = group / strata;
            const int plane = first + int(index);
            const uint slot = uint(plane - frame.first);
            const float depth = float(plane) * frame.pitch - frame.depth;
            const auto fallen = [&]() __attribute__((always_inline)) {
                const shader_weather_plane moved = planes[slot];
                const metal_seed_parameters seed = with<&metal_seed_parameters::stream>(weather.elements.seed, moved.key);
                const metal_scatter_parameters scatter = with<&metal_scatter_parameters::seed, &metal_scatter_parameters::travel>(weather.elements, seed, moved.travel);
                const Scatter_lattice lattice = scatter_lattice(scatter, scatter_start(scatter) + int(group % strata));
                const float footprint = depth * frame.angle;
                const float2 point = heading.xy * (depth / heading.z);
                const float length = metal::fast::length(float2(moved.trail));
                const float2 along = safe_normalize(float2(moved.trail));
                const float width = metal::max(scatter_attribute_bound(shape, lattice).x, 0.65F * footprint);
                const float2 reach = metal::abs(along) * trail(length, lattice) + width;
                const Scatter_band plan = scatter_window(lattice, point, -reach, reach, shape.jitter, trail(length, lattice) > width ? along : float2(0.0F), width, width);
                const float edge = metal::saturate((depth - visible.x) / frame.pitch) * metal::saturate((visible.y - depth) / frame.pitch);
                return Sheet{plan, point, along, length, footprint, edge, branch(seeded(seed), 1U), index, plan.count};
            };
            return slot < frame.planes && depth > visible.x && depth < visible.y ? fallen() : Sheet{{}, float2(0.0F), float2(0.0F), 0.0F, 0.0F, 0.0F, 0U, index, 0U};
        };
        const auto visited = [&](const Sheet sheet, const uint index, const Transmission held) __attribute__((always_inline)) {
            const bool same = held.sheet == sheet.index;
            const auto read =
                scatter_reader(fields, {float4(0.0F, 0.0F, extent), float2(at) + 0.5F, 1.0F, metal_display_encoding_linear_srgb, {}}, color, 0.5F * extent, float2(1.0F / sheet.footprint));
            const auto opacity = [&](const float covered, const Scattered drop, const float2 offset, const Scatter_lattice lattice) __attribute__((always_inline)) {
                const float streak_len = trail(sheet.length, lattice);
                const float width = metal::max(sheet.pixel(), drop.size);
                const float resolved = metal::saturate(drop.size / width);
                const float clamped = metal::clamp(metal::dot(offset, sheet.heading), -streak_len, streak_len);
                const bool streak = streak_len > width;
                const float head = streak ? metal::saturate(0.5F + 0.5F * clamped / streak_len) : 1.0F;
                const float tapered_width = width * metal::mix(weather.tail_width, 1.0F, head);
                const float radial = metal::fast::length(offset - sheet.heading * clamped) / metal::max(tapered_width, FLT_MIN);
                const float rim = weather.edge_softness > 0.0F ? 1.0F - metal::smoothstep(1.0F - weather.edge_softness, 1.0F, radial) : float(radial < 1.0F);
                const float streak_fade = streak ? metal::mix(weather.tail_opacity, weather.head_opacity, metal::fast::powr(head, weather.trail_falloff)) : 1.0F;
                const float coverage = rim * metal::fast::exp(-1.2F * radial * radial) * streak_fade * resolved * metal::mix(resolved, 0.82F, metal::saturate(streak_len / width));
                return covered + (1.0F - covered) * metal::saturate(drop.gain * drop.share * coverage);
            };
            const auto near = [&](const Scatter_band plan, const float2 site) __attribute__((always_inline)) {
                const float2 delta = site - sheet.point;
                return metal::abs(wedge(delta, sheet.heading)) <= plan.reach && metal::abs(metal::dot(delta, sheet.heading)) <= trail(sheet.length, plan.lattice) + plan.reach;
            };
            const float cover = scatter_visited(with<&Scatter_population::field>(shape, sheet.field), sheet.plan, index, sheet.point, 0.0F, read, same ? held.covered : 0.0F, opacity, near);
            return Transmission{same ? held.passed : held.closed(weather.tint.a), cover, sheet.edge, sheet.index};
        };
        const uint sheets = weather.tint.a > 0.0F ? Steps<shader_weather_maximum_layers>(frame.layers).count * strata : 0U;
        return fold_groups(Steps<shader_weather_most_visits>(), sheets, Transmission{metal::fast::exp(-weather.haze * far), 0.0F, 0.0F, 0U}, opened, visited).closed(weather.tint.a);
    };
    const float held = heading.z > 0.0F && far > 0.0F ? transmission() : 1.0F;
    output.write(blend_normal_premul(source.read(at), float4(weather.tint.rgb, 1.0F) * (1.0F - held)), at);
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
        const float rim = (0.7F * coarse + 0.3F * erosion) * snow.erosion;
        const float elevation = metal::smoothstep(-snow.feather, snow.feather, point.y - snow.height + rim * snow.feather);
        const float slope = metal::smoothstep(snow.slope.x, snow.slope.y, normal.y + rim);
        const float settle = elevation * slope * metal::saturate(normal.y / snow.slope.x);
        const float diffuse = metal::saturate(metal::dot(safe_normalize(normal + snow.relief * float3(coarse, 0.0F, erosion)), snow.light));
        const float3 lighting = metal::mix(snow.sky * (1.0F - 0.55F * snow.shade), snow.sun, metal::saturate(sky * metal::mix(snow.sky_fill, 1.0F, diffuse)));
        const auto glints = [&] {
            const auto gap = [&](const int2 step) {
                const uint2 to = uint2(int2(at) + step);
                const float4 beside = metal::all(to < uint2(positions.get_width(), positions.get_height())) ? positions.read(to) : float4(0.0F);
                return beside.w > 0.0F ? metal::distance(beside.xyz, point.xyz) : INFINITY;
            };
            const float frequency = snow.grain * snow.sparkle_scale;
            const float footprint = frequency * metal::max(metal::min(gap(int2(-1, 0)), gap(int2(1, 0))), metal::min(gap(int2(0, -1)), gap(int2(0, 1))));
            const float pick = unit_draws(int4(as_type<int3>(metal::floor(point.xyz * frequency)), 0), branch(snow.seed, 2U)).x;
            return metal::mix(metal::smoothstep(1.0F - snow.sparkle_density, 1.0F, pick), 0.5F * snow.sparkle_density, metal::smoothstep(0.5F, 2.0F, footprint)) * diffuse * sky * snow.sparkle;
        };
        const float sparkle = snow.sparkle > 0.0F && snow.sparkle_density > 0.0F && snow.sparkle_scale > 0.0F ? glints() : 0.0F;
        const float shade = 1.0F - coverage * snow.occlusion * metal::smoothstep(0.0F, 0.45F, settle) * (1.0F - metal::smoothstep(0.45F, 0.92F, settle));
        const float3 snow_rgb = (snow.tint.rgb * lighting + sparkle * snow.sun) * base.a;
        return float4(metal::mix(base.rgb, snow_rgb, coverage * settle) * shade, base.a);
    };
    output.write(point.w > 0.0F && coverage > 0.0F ? settled() : base, at);
}
