#include <metal_stdlib>

#include "graphics/imaging/media/panels.h"
#include "graphics/imaging/media/tubes.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/sampling.h"

// --- [VALUES] --------------------------------------------------------------------------

namespace {

constexpr constant metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
constexpr constant metal::sampler bordered(metal::coord::normalized, metal::address::clamp_to_zero, metal::filter::linear);

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto unworn(const metal::texture2d<float> burnt, const float2 place, const float wear) -> float3 {
    return metal::is_null_texture(burnt) ? float3(1.0F) : 1.0F - wear * burnt.sample(smooth, place, metal::level(0.0F)).rgb;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void display_respond(metal::texture2d<float, metal::access::write> state [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> prior [[texture(2)]],
    constant Display_response& response [[buffer(0)]]) {
    const uint2 at = grid_position();
    const float2 step = float2(texture_extent(picture)) / float2(texture_extent(state));
    const float3 target = area_average(picture, (float2(at) + 0.5F) * step, step).rgb;
    const float3 held = metal::is_null_texture(prior) ? target : prior.read(at).rgb;
    const float3 slowness = metal::select(float3(response.fall), float3(response.rise), target > held);
    state.write(float4(metal::mix(target, held, metal::exp(-response.interval / metal::max(slowness, FLT_MIN))), 1.0F), at);
}

template <uint Axis>
[[kernel]] void display_halo(
    metal::texture2d<float, metal::access::write> halo [[texture(0)]], metal::texture2d<float, metal::access::read> picture [[texture(1)]], constant Display_face& face [[buffer(0)]]) {
    constexpr float deviations = 3.0F;
    constexpr float widest = 64.0F;
    const uint2 at = grid_position();
    const int extent = int(texture_extent(halo)[Axis]);
    const float deviation = metal::clamp(M_SQRT1_2_F * display::halo_radius(face.glass) / face.size[Axis] * float(extent), FLT_EPSILON, widest / deviations);
    const float reach = metal::ceil(deviations * deviation);
    const float4 sum = fold(Steps<2U * uint(widest) + 1U>(2.0F * reach + 1.0F), float4(0.0F), [&](const uint index, const float4 held) {
        const float tap = float(index) - reach;
        const float weight = metal::exp(-0.5F * (tap / deviation) * (tap / deviation));
        const int2 beside = int2(at) + int(tap) * int2(Axis == 0U, Axis == 1U);
        const bool lit = beside[Axis] >= 0 && beside[Axis] < extent;
        return held + weight * float4(lit ? clamped(picture, beside).rgb : float3(0.0F), 1.0F);
    });
    halo.write(float4(sum.rgb / sum.a, 1.0F), at);
}

INSTANTIATE_KERNEL("display_halo_across", display_halo, 0U);
INSTANTIATE_KERNEL("display_halo_down", display_halo, 1U);

[[kernel]] void tube_beam(
    metal::texture2d<float, metal::access::write> beam [[texture(0)]], metal::texture2d<float, metal::access::read> picture [[texture(1)]], constant Display_tube& tube [[buffer(0)]]) {
    constexpr float samples_per_radius = 4.0F;
    const uint2 at = grid_position();
    const display::Raster raster{&tube};
    const float2 size = tube.screen.face.size;
    const float2 texels = float2(texture_extent(picture));
    const float2 place = shading::sample_position(at) / float2(beam.get_width(), tube.lines);
    const float texel = raster.swept().x / texels.x;
    const float3 dark = raster.spot(float3(0.0F));
    const float3 error = raster.landing((place - 0.5F) * size, 0U);
    const float stride = metal::max(metal::floor(metal::min(dark.x, raster.spot(float3(1.0F)).x) / (samples_per_radius * texel)), 1.0F);
    const float width = stride * texel;
    const float reached = (place.x - 0.5F) * size.x + 0.5F * raster.swept().x;
    const float2 ends = (reached + float2(-1.0F, 1.0F) * raster.reach(error)) / width;
    const auto swept = [&](const display::Beam held, const float column, const float count) {
        const float3 light = area_average(picture, float2(column * stride, place.y * texels.y), float2(count * stride, texels.y / float(tube.lines))).rgb;
        const float3 radius = raster.spot(light);
        const float3 share = light * display::spot_share(reached - error - column * width, count * width, radius);
        return display::Beam{held.energy + share, held.radius + share * radius};
    };
    const auto land = [&] {
        const display::Beam landed = display::fold_reached<128U>(ends, metal::ceil(texels.x / stride), display::Beam{}, swept);
        beam.write(float4(landed.energy, 1.0F), at);
        beam.write(float4(safe_div(landed.radius, landed.energy, dark), 1.0F), at + uint2(0U, tube.lines));
    };
    at.y < tube.lines ? land() : void();
}

[[kernel]] void tube_face(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> beam [[texture(1)]],
    metal::texture2d<float> halo [[texture(2)]],
    metal::texture2d<float> prior [[texture(3)]],
    metal::texture2d<float> burnt [[texture(4)]],
    constant Display_tube& tube [[buffer(0)]],
    constant Display_view& view [[buffer(1)]]) {
    const uint2 at = grid_position();
    const display::Raster raster{&tube};
    const auto half_of = [](const metal::texture2d<float> plane, const float2 place, const float row) { return plane.sample(smooth, float2(place.x, 0.5F * (place.y + row)), metal::level(0.0F)).rgb; };
    const auto landed = [&](const float2 place) { return display::Beam{unworn(burnt, place, tube.screen.wear) * half_of(beam, place, 0.0F), half_of(beam, place, 1.0F)}; };
    const auto older = [&](const float2 place, const display::Beam current) {
        return metal::is_null_texture(prior) ? current.energy : unworn(burnt, place, tube.screen.wear) * half_of(prior, place, 0.0F);
    };
    const auto glow = [&](const float2 point) { return raster.gathered() * halo.sample(bordered, point / raster.swept() + 0.5F, metal::level(0.0F)).rgb; };
    const auto light = [&](const display::Sight sight) { return float4(raster.shown(view, sight, landed, older, glow), 1.0F); };
    output.write(display::viewed(tube.screen.face, view, float2(at) + 0.5F, float2(texture_extent(output)), light, glow), at);
}

[[kernel]] void panel_face(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float> halo [[texture(2)]],
    metal::texture2d<float, metal::access::read> prior [[texture(3)]],
    metal::texture2d<float> burnt [[texture(4)]],
    constant Display_panel& panel [[buffer(0)]],
    constant Display_view& view [[buffer(1)]]) {
    const uint2 at = grid_position();
    const float2 size = panel.screen.face.size;
    const float2 texels = float2(texture_extent(picture)) / size;
    const auto read = [&](const display::Footprint cell, const bool older) {
        return unworn(burnt, cell.center / size, panel.screen.wear) * area_average(older && !metal::is_null_texture(prior) ? prior : picture, cell.center * texels, cell.extent * texels).rgb;
    };
    const auto glow = [&](const float2 point) { return panel.screen.layout.indexed != 0U ? float3(0.0F) : halo.sample(bordered, point / size + 0.5F, metal::level(0.0F)).rgb; };
    const auto light = [&](const display::Sight sight) { return float4(display::panel_light(&panel, view, sight, read), 1.0F); };
    output.write(display::viewed(panel.screen.face, view, float2(at) + 0.5F, float2(texture_extent(output)), light, glow), at);
}
