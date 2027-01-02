#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/textures.h"

#include "displays.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint halo_axis [[function_constant(imaging_display_constant_halo_axis)]];
constant bool scanned [[function_constant(imaging_display_constant_scanned)]];

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [STATE]

[[kernel]] void imaging_display_respond(metal::texture2d<float, metal::access::write> state [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> prior [[texture(2)]],
    constant imaging_display_response& response [[buffer(0)]],
    constant float& interval [[buffer(1)]]) {
    const uint2 at = grid_position();
    const float2 step = float2(texture_extent(picture)) / float2(texture_extent(state));
    const float3 target = area_average(picture, graphics::shading::sample_position(at) * step, step).rgb;
    const float3 held = read_or(prior, at, float4(target, 1.0F)).rgb;
    const float3 driven = metal::max(target + response.overdrive * (target - held), 0.0F);
    const float3 slowness = metal::select(float3(response.fall), float3(response.rise), target > held);
    const float3 lagging = interval > 0.0F ? metal::exp(-interval / metal::max(slowness, FLT_MIN)) : float3(0.0F);
    const float3 share = metal::mix(lagging, 1.0F, response.residue);
    state.write(float4(metal::mix(driven, held, share), 1.0F), at);
}

[[kernel]] void imaging_display_wear(metal::texture2d<float, metal::access::write> dose [[texture(0)]],
    metal::texture2d<float, metal::access::read> light [[texture(1)]],
    metal::texture2d<float, metal::access::read> prior [[texture(2)]],
    constant imaging_display_screen& screen [[buffer(0)]],
    constant float& years [[buffer(1)]]) {
    const uint2 at = grid_position();
    const imaging_display_face face = screen.face;
    const imaging_display_wall wall = screen.wall;
    const float2 count = float2(imaging_display_faces(wall));
    const float2 place = graphics::shading::sample_position(at) / float2(texture_extent(dose)) * count;
    const float2 index = metal::min(metal::floor(place), count - 1.0F);
    const auto shown = graphics::imaging::wall_face(face, wall, uint2(index));
    const float2 texels = float2(texture_extent(light));
    const float2 extent = float2(face.size) / shown.span * texels * count / float2(texture_extent(dose));
    const float3 given = area_average(light, shown.place((place - index) * float2(face.size)) * texels, extent).rgb;
    dose.write(float4(read_or(prior, at, float4(0.0F)).rgb + years * shown.light * given, 1.0F), at);
}

// --- [HOUSING]

[[kernel]] void imaging_display_halo(
    metal::texture2d<float, metal::access::write> halo [[texture(0)]], metal::texture2d<float, metal::access::read> picture [[texture(1)]], constant imaging_display_screen& screen [[buffer(0)]]) {
    constexpr float deviations = 3.0F;
    constexpr float widest = 64.0F;
    const uint2 at = grid_position();
    const int extent = int(texture_extent(halo)[halo_axis]);
    const int2 step(halo_axis == 0U, halo_axis == 1U);
    const float across = screen.face.size[halo_axis] * float(imaging_display_pictures(screen.wall)[halo_axis]);
    const float deviation = metal::clamp(M_SQRT1_2_F * imaging_display_halo_radius(screen.face.glass) / across * float(extent), FLT_EPSILON, widest / deviations);
    const float reach = metal::ceil(deviations * deviation);
    const auto tap = [&](const int delta) {
        const int2 beside = int2(at) + delta * step;
        return beside[halo_axis] >= 0 && beside[halo_axis] < extent ? picture.read(uint2(beside)).rgb : float3(0.0F);
    };
    const float4 sum = fold(Steps<uint(widest)>(reach), float4(picture.read(at).rgb, 1.0F), [&](const uint index, const float4 held) {
        const int delta = int(index) + 1;
        return held + gaussian_weight(float(delta * delta), deviation) * float4(tap(-delta) + tap(delta), 2.0F);
    });
    halo.write(float4(sum.rgb / sum.a, 1.0F), at);
}

// --- [BEAM]

[[kernel]] void imaging_tube_supply(metal::texture2d<float, metal::access::write> load [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    constant imaging_display& machine [[buffer(0)]],
    const uint2 index [[threadgroup_position_in_grid]]) {
    const Worker worker = Worker::active();
    const uint2 count = imaging_display_pictures(machine.screen.wall);
    const uint2 extent = texture_extent(picture);
    const uint2 first = index * extent / count;
    const uint2 size = metal::max((index + 1U) * extent / count - first, 1U);
    const auto current = [&](const uint row) {
        const auto lit = [&](const uint column, const float held) { return held + luminance(picture.read(first + uint2(column, row)).rgb); };
        return metal::simd_sum(fold_share<shading_grid_longest_side / least_lanes>(size.x, worker, 0.0F, lit)) / float(size.x);
    };
    const float share = -expm1(-1.0F / metal::max(machine.screen.rate * machine.beam.supply_time * float(size.y), FLT_EPSILON));
    const float2 settled = fold(Steps<shading_grid_longest_side>(size.y), float2(0.0F), [&](const uint row, const float2 held) {
        const float drawn = current(row);
        return float2(metal::mix(held.x, drawn, share), held.y + drawn / float(size.y));
    });
    fold(Steps<shading_grid_longest_side>(size.y), settled.x, [&](const uint row, const float held) {
        const float next = metal::mix(held, current(row), share);
        metal::simd_is_first() ? load.write(float4(next, settled.y, 0.0F, 1.0F), uint2(index.x, first.y + row)) : void();
        return next;
    });
}

[[kernel]] void imaging_tube_beam(metal::texture2d<float, metal::access::write> beam [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float> load [[texture(2)]],
    constant imaging_display& machine [[buffer(0)]]) {
    constexpr float samples_per_radius = 4.0F;
    const uint2 at = grid_position();
    const imaging_display_face face = machine.screen.face;
    const imaging_display_wall wall = machine.screen.wall;
    const float2 count = float2(imaging_display_pictures(wall));
    const uint lines = machine.beam.lines.count * uint(count.y);
    const float2 whole = graphics::shading::sample_position(at) / float2(beam.get_width(), lines);
    const float2 index = metal::min(metal::floor(whole * count), count - 1.0F);
    const float2 place = whole * count - index;
    const float2 size = face.size;
    const auto shown = graphics::imaging::wall_face(face, wall, uint2(index));
    const float2 texels = float2(texture_extent(picture));
    const float2 corner = shown.place(float2(0.0F)) * texels;
    const float2 extent = size / shown.span * texels;
    const float2 drawn = sampled_or(load, float2((index.x + 0.5F) / count.x, whole.y), float4(0.0F)).xy;
    const graphics::imaging::Raster raster{&machine, drawn};
    const float swept_width = raster.swept().x;
    const float texel = swept_width / extent.x;
    const float3 dark = raster.spot(float3(0.0F));
    const float3 error = raster.landing((place - 0.5F) * size, 0U);
    const float stride = metal::max(metal::floor(metal::min(dark.x, raster.spot(float3(1.0F)).x) / (samples_per_radius * texel)), 1.0F);
    const float width = stride * texel;
    const float reached = (place.x - 0.5F) * size.x + 0.5F * swept_width;
    const float2 ends = (reached + float2(-1.0F, 1.0F) * raster.reach(error)) / width;
    const auto swept = [&](const graphics::imaging::Beam held, const float column, const float columns) {
        const float3 light = area_average(picture, corner + float2(column * stride, place.y * extent.y), float2(columns * stride, extent.y / float(machine.beam.lines.count))).rgb;
        const float3 radius = raster.spot(light);
        const float3 share = light * graphics::imaging::crossed(reached - error - column * width, float3(0.5F * columns * width), radius);
        return graphics::imaging::Beam{held.energy + share, held.radius + share * radius};
    };
    const auto land = [&] {
        const graphics::imaging::Beam landed = graphics::imaging::fold_reached<128U>(ends, extent.x / stride, graphics::imaging::Beam{}, swept);
        beam.write(float4(landed.energy, 1.0F), at);
        beam.write(float4(safe_div(landed.radius, landed.energy, dark), 1.0F), at + uint2(0U, lines));
    };
    at.y < lines ? land() : void();
}

// --- [CELLS]

[[kernel]] void imaging_panel_zones(
    metal::texture2d<float, metal::access::write> zones [[texture(0)]], metal::texture2d<float, metal::access::read> picture [[texture(1)]], const uint2 at [[threadgroup_position_in_grid]]) {
    const uint2 count = texture_extent(zones);
    const uint2 extent = texture_extent(picture);
    const uint2 first = at * extent / count;
    const uint2 size = metal::max((at + 1U) * extent / count - first, 1U);
    const uint texels = size.x * size.y;
    const float2 seen = fold_share<imaging_display_reduced_columns * imaging_display_reduced_rows / least_lanes>(texels, Worker::active(), float2(0.0F), [&](const uint index, const float2 held) {
        const float3 light = picture.read(first + uint2(index % size.x, index / size.x)).rgb;
        const float most = metal::max3(light.r, light.g, light.b);
        return float2(held.x + most, metal::max(held.y, most));
    });
    const float level = metal::mix(metal::simd_sum(seen.x) / float(texels), metal::simd_max(seen.y), 0.75F);
    metal::simd_is_first() ? zones.write(float4(level), at) : void();
}

// --- [VIEW]

[[kernel]] void imaging_display_seen(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> picture [[texture(1)]],
    metal::texture2d<float> prior [[texture(2)]],
    metal::texture2d<float> halo [[texture(3)]],
    metal::texture2d<float> supply [[texture(4)]],
    metal::texture2d<float> dose [[texture(5)]],
    metal::texture2d<float> tile [[texture(6)]],
    metal::texture2d<float> surface [[texture(7)]],
    constant imaging_display& machine [[buffer(0)]],
    constant imaging_display_viewing& view [[buffer(1)]],
    constant uint4& window [[buffer(2)]]) {
    const uint2 at = grid_position();
    const imaging_display_wall wall = machine.screen.wall;
    const float2 size = machine.screen.face.size;
    const uint2 count = imaging_display_pictures(wall);
    const auto picture_of = [&](const graphics::imaging::Wall_face shown) { return wall.repeated != 0U ? uint2(0U) : shown.index; };
    const auto raster_for = [&](const graphics::imaging::Wall_face shown) {
        const uint2 index = picture_of(shown);
        const auto load = [&] { return supply.read(uint2(index.x, index.y * supply.get_height() / count.y)).y; };
        return graphics::imaging::Raster{&machine, float2(scanned && !metal::is_null_texture(supply) ? load() : 0.0F)};
    };
    const graphics::imaging::Mask mask{&machine.screen, graphics::imaging::Pictured_tile{tile}};
    const auto worn = [&](const uint2 index, const float2 share) {
        const float2 place = (float2(index) + share) / float2(imaging_display_faces(wall));
        return metal::is_null_texture(dose) ? float3(1.0F) : graphics::imaging::unworn(machine.screen.life, dose.sample(unit_linear, place, metal::level(0.0F)).rgb);
    };
    const auto glow = [&](const float2 point, const graphics::imaging::Wall_face shown) {
        const auto raster = raster_for(shown);
        const float2 lit = scanned ? point / raster.swept() * size : point;
        return (scanned ? raster.gathered() : 1.0F) * halo.sample(zero_linear, shown.place(lit + 0.5F * size), metal::level(0.0F)).rgb;
    };
    const auto beamed = [&](const graphics::imaging::Sight sight, const graphics::imaging::Wall_face shown) {
        const float2 index = float2(picture_of(shown));
        const auto half_of = [&](const metal::texture2d<float> plane, const graphics::imaging::Footprint place, const float half_index) {
            constexpr uint taps = 16U;
            const float inset = 0.5F * float(count.x) / float(plane.get_width());
            const Steps<taps> steps(metal::max(metal::ceil(0.5F * place.extent.x / (2.0F * inset)), 1.0F));
            return fold(steps, float3(0.0F), [&](const uint tap, const float3 held) {
                const float across = metal::clamp(place.center.x + ((float(tap) + 0.5F) / float(steps.count) - 0.5F) * place.extent.x, inset, 1.0F - inset);
                const float2 uv((index.x + across) / float(count.x), 0.5F * ((index.y + place.center.y) / float(count.y) + half_index));
                return held + plane.sample(unit_linear, uv, metal::level(0.0F)).rgb / float(steps.count);
            });
        };
        const auto aged = [&](const graphics::imaging::Footprint place) { return worn(shown.index, place.center); };
        const auto landed = [&](const graphics::imaging::Footprint place) { return graphics::imaging::Beam{aged(place) * half_of(picture, place, 0.0F), half_of(picture, place, 1.0F)}; };
        const auto older = [&](const graphics::imaging::Footprint place, const graphics::imaging::Beam current) {
            return metal::is_null_texture(prior) ? current.energy : aged(place) * half_of(prior, place, 0.0F);
        };
        return raster_for(shown).light(view, sight, landed, older, glow(sight.point, shown), mask);
    };
    const auto held = [&](const graphics::imaging::Sight sight, const graphics::imaging::Wall_face shown) {
        const float2 texels = float2(texture_extent(picture));
        const auto read = [&](const graphics::imaging::Wall_face on, const graphics::imaging::Footprint cell, const bool older) {
            const auto source = older && !metal::is_null_texture(prior) ? prior : picture;
            return worn(on.index, cell.center / size) * area_average(source, on.place(cell.center) * texels, cell.extent / on.span * texels).rgb;
        };
        const auto dimmed = [&](const float2 place) { return metal::is_null_texture(supply) ? 1.0F : metal::saturate(cubic_bspline(supply, place * float2(texture_extent(supply))).r); };
        return graphics::imaging::cell_light(&machine, view, sight, shown, mask, read, dimmed);
    };
    const auto light = [&](const graphics::imaging::Sight sight, const graphics::imaging::Wall_face shown) { return float4(scanned ? beamed(sight, shown) : held(sight, shown), 1.0F); };
    const auto wall_light = [&](const float2 share) { return sampled_or(surface, share, float4(1.0F)).rgb; };
    output.write(graphics::imaging::seen(&machine, view, graphics::shading::sample_position(at + window.xy), float2(window.zw), light, glow, wall_light), at);
}
