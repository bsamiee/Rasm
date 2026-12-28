#include <metal_stdlib>

#include "displays.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/textures.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint halo_axis [[function_constant(display_constant_halo_axis)]];

namespace {

constexpr constant metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
constexpr constant metal::sampler bordered(metal::coord::normalized, metal::address::clamp_to_zero, metal::filter::linear);

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto worn(const metal::texture2d<float> dose, constant Display_screen& screen, const uint2 index, const float2 share) -> float3 {
    const float2 place = (float2(index) + share) / float2(display::faces(screen.wall));
    return metal::is_null_texture(dose) ? float3(1.0F) : display::unworn(screen.life, dose.sample(smooth, place, metal::level(0.0F)).rgb);
}

inline auto pictured_wall(const metal::texture2d<float> surface) {
    return [surface](const float2 share) { return metal::is_null_texture(surface) ? float3(1.0F) : surface.sample(smooth, share, metal::level(0.0F)).rgb; };
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [STATE]

[[kernel]] void imaging_display_respond(metal::texture2d<float, metal::access::write> state [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> prior [[texture(2)]],
    constant Display_response& response [[buffer(0)]],
    constant float& interval [[buffer(1)]]) {
    const uint2 at = grid_position();
    const float2 step = float2(texture_extent(picture)) / float2(texture_extent(state));
    const float3 target = area_average(picture, shading::sample_position(at) * step, step).rgb;
    const float3 held = metal::is_null_texture(prior) ? target : prior.read(at).rgb;
    const float3 driven = metal::max(target + response.overdrive * (target - held), 0.0F);
    const float3 slowness = metal::select(float3(response.fall), float3(response.rise), target > held);
    const float3 lagging = interval > 0.0F ? metal::exp(-interval / metal::max(slowness, FLT_MIN)) : float3(0.0F);
    const float3 share = metal::mix(lagging, 1.0F, response.residue);
    state.write(float4(metal::mix(driven, held, share), 1.0F), at);
}

[[kernel]] void imaging_display_wear(metal::texture2d<float, metal::access::write> dose [[texture(0)]],
    metal::texture2d<float, metal::access::read> light [[texture(1)]],
    metal::texture2d<float, metal::access::read> prior [[texture(2)]],
    constant Display_screen& screen [[buffer(0)]],
    constant float& years [[buffer(1)]]) {
    const uint2 at = grid_position();
    const Display_face face = screen.face;
    const Display_wall wall = screen.wall;
    const float2 count = float2(display::faces(wall));
    const float2 place = shading::sample_position(at) / float2(texture_extent(dose)) * count;
    const float2 index = metal::min(metal::floor(place), count - 1.0F);
    const auto shown = display::wall_face(face, wall, uint2(index));
    const float2 texels = float2(texture_extent(light));
    const float2 extent = float2(face.size) / shown.span * texels * count / float2(texture_extent(dose));
    const float3 given = area_average(light, shown.place((place - index) * float2(face.size)) * texels, extent).rgb;
    dose.write(float4(read_or(prior, at, float4(0.0F)).rgb + years * shown.light * given, 1.0F), at);
}

// --- [HOUSING]

[[kernel]] void imaging_display_halo(
    metal::texture2d<float, metal::access::write> halo [[texture(0)]], metal::texture2d<float, metal::access::read> picture [[texture(1)]], constant Display_screen& screen [[buffer(0)]]) {
    constexpr float deviations = 3.0F;
    constexpr float widest = 64.0F;
    const uint2 at = grid_position();
    const int extent = int(texture_extent(halo)[halo_axis]);
    const float across = screen.face.size[halo_axis] * float(display::pictures(screen.wall)[halo_axis]);
    const float deviation = metal::clamp(M_SQRT1_2_F * display::halo_radius(screen.face.glass) / across * float(extent), FLT_EPSILON, widest / deviations);
    const float reach = metal::ceil(deviations * deviation);
    const float4 sum = fold(Steps<2U * uint(widest) + 1U>(2.0F * reach + 1.0F), float4(0.0F), [&](const uint index, const float4 held) {
        const float tap = float(index) - reach;
        const float weight = gaussian_weight(tap * tap, deviation);
        const int2 beside = int2(at) + int(tap) * int2(halo_axis == 0U, halo_axis == 1U);
        const bool lit = beside[halo_axis] >= 0 && beside[halo_axis] < extent;
        return held + weight * float4(lit ? clamped(picture, beside).rgb : float3(0.0F), 1.0F);
    });
    halo.write(float4(sum.rgb / sum.a, 1.0F), at);
}

// --- [BEAM]

[[kernel, required_threads_per_threadgroup(display_group_lanes, 1, 1)]] void imaging_tube_supply(metal::texture2d<float, metal::access::write> load [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    constant imaging_display& machine [[buffer(0)]],
    const uint2 index [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]]) {
    const uint2 count = display::pictures(machine.screen.wall);
    const uint2 extent = texture_extent(picture);
    const uint2 first = index * extent / count;
    const uint2 size = metal::max((index + 1U) * extent / count - first, 1U);
    const auto current = [&](const uint row) {
        const auto lit = [&](const uint column, const float held) { return held + luminance(picture.read(first + uint2(column, row)).rgb); };
        return metal::simd_sum(fold_share<grid_longest_side / display_group_lanes>(size.x, {lane, display_group_lanes}, 0.0F, lit)) / float(size.x);
    };
    const float share = -expm1(-1.0F / metal::max(machine.screen.rate * machine.beam.supply_time * float(size.y), FLT_EPSILON));
    const auto followed = [&](const uint row, const float2 held) {
        const float drawn = current(row);
        return float2(metal::mix(held.x, drawn, share), held.y + drawn / float(size.y));
    };
    const float2 settled = fold(Steps<grid_longest_side>(size.y), float2(0.0F), followed);
    fold(Steps<grid_longest_side>(size.y), settled, [&](const uint row, const float2 held) {
        const float2 next = float2(followed(row, held).x, settled.y);
        lane == 0U ? load.write(float4(next, 0.0F, 1.0F), uint2(index.x, first.y + row)) : void();
        return next;
    });
}

[[kernel]] void imaging_tube_beam(metal::texture2d<float, metal::access::write> beam [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float> load [[texture(2)]],
    constant imaging_display& machine [[buffer(0)]]) {
    constexpr float samples_per_radius = 4.0F;
    const uint2 at = grid_position();
    const Display_face face = machine.screen.face;
    const Display_wall wall = machine.screen.wall;
    const float2 count = float2(display::pictures(wall));
    const uint lines = machine.beam.lines * uint(count.y);
    const float2 whole = shading::sample_position(at) / float2(beam.get_width(), lines);
    const float2 index = metal::min(metal::floor(whole * count), count - 1.0F);
    const float2 place = whole * count - index;
    const float2 size = face.size;
    const auto shown = display::wall_face(face, wall, uint2(index));
    const float2 texels = float2(texture_extent(picture));
    const float2 corner = shown.place(float2(0.0F)) * texels;
    const float2 extent = size / shown.span * texels;
    const float2 drawn = metal::is_null_texture(load) ? float2(0.0F) : load.sample(smooth, float2((index.x + 0.5F) / count.x, whole.y), metal::level(0.0F)).xy;
    const display::Raster raster{&machine, drawn};
    const float texel = raster.swept().x / extent.x;
    const float3 dark = raster.spot(float3(0.0F));
    const float3 error = raster.landing((place - 0.5F) * size, 0U);
    const float stride = metal::max(metal::floor(metal::min(dark.x, raster.spot(float3(1.0F)).x) / (samples_per_radius * texel)), 1.0F);
    const float width = stride * texel;
    const float reached = (place.x - 0.5F) * size.x + 0.5F * raster.swept().x;
    const float2 ends = (reached + float2(-1.0F, 1.0F) * raster.reach(error)) / width;
    const auto swept = [&](const display::Beam held, const float column, const float columns) {
        const float3 light = area_average(picture, corner + float2(column * stride, place.y * extent.y), float2(columns * stride, extent.y / float(machine.beam.lines))).rgb;
        const float3 radius = raster.spot(light);
        const float3 share = light * display::crossed(reached - error - column * width, float3(0.5F * columns * width), radius);
        return display::Beam{held.energy + share, held.radius + share * radius};
    };
    const auto land = [&] {
        const display::Beam landed = display::fold_reached<128U>(ends, metal::ceil(extent.x / stride), display::Beam{}, swept);
        beam.write(float4(landed.energy, 1.0F), at);
        beam.write(float4(safe_div(landed.radius, landed.energy, dark), 1.0F), at + uint2(0U, lines));
    };
    at.y < lines ? land() : void();
}

[[kernel]] void imaging_tube_face(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> beam [[texture(1)]],
    metal::texture2d<float> prior [[texture(2)]],
    metal::texture2d<float> halo [[texture(3)]],
    metal::texture2d<float> load [[texture(4)]],
    metal::texture2d<float> dose [[texture(5)]],
    metal::texture2d<float> tile [[texture(6)]],
    metal::texture2d<float> surface [[texture(7)]],
    constant imaging_display& machine [[buffer(0)]],
    constant Display_view& view [[buffer(1)]]) {
    const uint2 at = grid_position();
    const Display_wall wall = machine.screen.wall;
    const float2 size = machine.screen.face.size;
    const float2 count = float2(display::pictures(wall));
    const float drawn = metal::is_null_texture(load) ? 0.0F : load.sample(smooth, float2(0.5F), metal::level(0.0F)).y;
    const display::Raster raster{&machine, float2(drawn)};
    const display::Mask mask{&machine.screen, display::Pictured_tile{tile}};
    const auto half_of = [&](const metal::texture2d<float> plane, const display::Footprint place, const display::Wall_face shown, const float half_index) {
        constexpr uint taps = 16U;
        const float2 index = wall.repeated != 0U ? float2(0.0F) : float2(shown.index);
        const float inset = 0.5F * count.x / float(plane.get_width());
        const Steps<taps> steps(metal::max(metal::ceil(0.5F * place.extent.x / (2.0F * inset)), 1.0F));
        return fold(steps, float3(0.0F), [&](const uint tap, const float3 held) {
            const float across = metal::clamp(place.center.x + ((float(tap) + 0.5F) / float(steps.count) - 0.5F) * place.extent.x, inset, 1.0F - inset);
            const float2 uv((index.x + across) / count.x, 0.5F * ((index.y + place.center.y) / count.y + half_index));
            return held + plane.sample(smooth, uv, metal::level(0.0F)).rgb / float(steps.count);
        });
    };
    const auto glow = [&](const float2 point, const display::Wall_face shown) {
        return raster.gathered() * halo.sample(bordered, shown.place((point / raster.swept() + 0.5F) * size), metal::level(0.0F)).rgb;
    };
    const auto light = [&](const display::Sight sight, const display::Wall_face shown) {
        const auto aged = [&](const display::Footprint place) { return worn(dose, machine.screen, shown.index, place.center); };
        const auto landed = [&](const display::Footprint place) { return display::Beam{aged(place) * half_of(beam, place, shown, 0.0F), half_of(beam, place, shown, 1.0F)}; };
        const auto older = [&](const display::Footprint place, const display::Beam current) {
            return metal::is_null_texture(prior) ? current.energy : aged(place) * half_of(prior, place, shown, 0.0F);
        };
        return float4(raster.light(view, sight, landed, older, glow(sight.point, shown), mask), 1.0F);
    };
    output.write(display::seen(&machine, view, shading::sample_position(at), float2(texture_extent(output)), light, glow, pictured_wall(surface)), at);
}

// --- [CELLS]

[[kernel, required_threads_per_threadgroup(display_group_lanes, 1, 1)]] void imaging_panel_zones(
    metal::texture2d<float, metal::access::write> zones [[texture(0)]], metal::texture2d<float, metal::access::read> picture [[texture(1)]], const uint2 at [[threadgroup_position_in_grid]]) {
    const uint2 count = texture_extent(zones);
    const uint2 extent = texture_extent(picture);
    const uint2 first = at * extent / count;
    const uint2 size = metal::max((at + 1U) * extent / count - first, 1U);
    const uint texels = size.x * size.y;
    const float2 seen = fold_share<display_reduced_columns * display_reduced_rows / least_lanes>(texels, Worker::active(), float2(0.0F), [&](const uint index, const float2 held) {
        const float3 light = picture.read(first + uint2(index % size.x, index / size.x)).rgb;
        const float most = metal::max3(light.r, light.g, light.b);
        return float2(held.x + most, metal::max(held.y, most));
    });
    const float level = metal::mix(metal::simd_sum(seen.x) / float(texels), metal::simd_max(seen.y), 0.75F);
    metal::simd_is_first() ? zones.write(float4(level), at) : void();
}

[[kernel]] void imaging_panel_face(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> prior [[texture(2)]],
    metal::texture2d<float> halo [[texture(3)]],
    metal::texture2d<float> zones [[texture(4)]],
    metal::texture2d<float> dose [[texture(5)]],
    metal::texture2d<float> tile [[texture(6)]],
    metal::texture2d<float> surface [[texture(7)]],
    constant imaging_display& machine [[buffer(0)]],
    constant Display_view& view [[buffer(1)]]) {
    const uint2 at = grid_position();
    const float2 size = machine.screen.face.size;
    const float2 texels = float2(texture_extent(picture));
    const display::Mask mask{&machine.screen, display::Pictured_tile{tile}};
    const auto read = [&](const display::Wall_face shown, const display::Footprint cell, const bool older) {
        const auto source = older && !metal::is_null_texture(prior) ? prior : picture;
        return worn(dose, machine.screen, shown.index, cell.center / size) * area_average(source, shown.place(cell.center) * texels, cell.extent / shown.span * texels).rgb;
    };
    const auto dimmed = [&](const float2 place) { return metal::is_null_texture(zones) ? 1.0F : metal::saturate(cubic_bspline(zones, place * float2(texture_extent(zones))).r); };
    const auto light = [&](const display::Sight sight, const display::Wall_face shown) { return float4(display::cell_light(&machine, view, sight, shown, mask, read, dimmed), 1.0F); };
    const auto glow = [&](const float2 point, const display::Wall_face shown) { return halo.sample(bordered, shown.place(point + 0.5F * size), metal::level(0.0F)).rgb; };
    output.write(display::seen(&machine, view, shading::sample_position(at), float2(texture_extent(output)), light, glow, pictured_wall(surface)), at);
}
