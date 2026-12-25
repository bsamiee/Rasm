#include <metal_stdlib>

#include "graphics/shading/grid.h"
#include "graphics/shading/transport.h"
#include "graphics/viewport/reconstruction/history.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void history_accumulate(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> output_state [[texture(1)]],
    metal::texture2d<uint, metal::access::write> output_surface [[texture(2)]],
    metal::texture2d<float, metal::access::read> current [[texture(3)]],
    metal::texture2d<float, metal::access::read> motion [[texture(4)]],
    metal::texture2d<float, metal::access::read> depth [[texture(5)]],
    metal::texture2d<float, metal::access::read> normal [[texture(6)]],
    metal::texture2d<float> mean [[texture(7)]],
    metal::texture2d<float> state [[texture(8)]],
    metal::texture2d<uint> surface [[texture(9)]],
    constant metal_accumulation& settings [[buffer(0)]]) {
    constexpr metal::sampler border(metal::coord::pixel, metal::address::clamp_to_zero);
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    const uint2 id = grid_position();
    const float4 moved = motion.read(id);
    const shading::Surface here{depth.read(id).r, metal::is_null_texture(normal) ? float4(0.0F) : normal.read(id)};
    const auto rise = [&](const int2 axis) {
        const float2 sides(depth.read(edge, int2(id), axis).r - here.distance, here.distance - depth.read(edge, int2(id), -axis).r);
        return sides.x * sides.y > 0.0F ? metal::min(metal::abs(sides.x), metal::abs(sides.y)) : 0.0F;
    };
    const float slope = rise(int2(1, 0)) + rise(int2(0, 1));
    const shading::Surface before{here.distance + moved.w, here.normal};
    const auto agreement = [&](const int2 at) { return moved.z * before.agreement(shading::Surface::from(surface.read(border, at).xy), slope, settings); };
    const shading::History history = shading::accumulated(settings, current, mean, state, id, shading::sample_position(id) + moved.xy, agreement);
    output.write(history.mean, id);
    output_state.write(history.state(), id);
    output_surface.write(uint4(here.stored(), 0U, 0U), id);
}

[[kernel]] void froxels_accumulate(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    metal::texture3d<float, metal::access::write> output_state [[texture(1)]],
    metal::texture3d<float, metal::access::read> current [[texture(2)]],
    metal::texture3d<float> mean [[texture(3)]],
    metal::texture3d<float> state [[texture(4)]],
    constant Froxel_history& settings [[buffer(0)]],
    const uint3 id [[thread_position_in_grid]]) {
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const float3 size(current.get_width(), current.get_height(), current.get_depth());
    const metal_projection_parameters lens = settings.current.lens;
    const metal_camera_parameters previous = settings.previous;
    const Ray sight = ray(lens, window_of(lens), shading::sample_position(id.xy) * extent_of(lens) / size.xy);
    const float reached = settings.reach * shading::step_edge(float(id.z + 1U) / size.z, settings.growth);
    const float4 world = transform(settings.current.view_to_world) * float4(sight.origin + sight.direction * reached, 1.0F);
    const Projected seen = camera_pixel(previous, world);
    const float travelled = previous.lens.kind == metal_projection_code_orthographic ? seen.depth : metal::distance(world.xyz, transform(previous.view_to_world)[3].xyz);
    const float3 place(seen.point / extent_of(previous.lens), shading::step_share(travelled / settings.reach, settings.growth) - 0.5F / size.z);
    const bool inside = metal::all(metal::abs(place.xy - 0.5F) <= 0.5F) && place.z <= 1.0F;
    const auto stored = [&](const metal::texture3d<float> volume, const float2 offset) { return volume.sample(linear, place + float3(offset / size.xy, 0.0F)); };
    const shading::History prior = inside ? shading::History::from(stored(mean, float2(0.0F)), stored(state, float2(0.0F)).xyz) : shading::History{};
    const auto level = [&](const auto... corner) { return (... + rec709_luma(stored(mean, float2(corner & 1, corner >> 1) - 0.5F).rgb)) * 0.25F; };
    const auto window = [&](const auto... tap) { return metal::array<float4, 9>{{current.read(edge, int3(id), int3(tap % 3 - 1, tap / 3 - 1, 0))...}}; };
    const shading::History history = shading::accumulated(settings.accumulation, window(0, 1, 2, 3, 4, 5, 6, 7, 8), prior, level(0, 1, 2, 3));
    output.write(history.mean, id);
    output_state.write(history.state(), id);
}
