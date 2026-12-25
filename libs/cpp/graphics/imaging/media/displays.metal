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
constexpr constant metal::sampler bordered_texels(metal::coord::pixel, metal::address::clamp_to_zero);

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
[[kernel]] void display_halo(metal::texture2d<float, metal::access::write> halo [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    constant Display_face& face [[buffer(0)]]) {
    constexpr float deviations = 3.0F;
    constexpr float widest = 64.0F;
    const uint2 at = grid_position();
    const float2 step = float2(texture_extent(picture)) / float2(texture_extent(halo));
    const float deviation = metal::clamp(M_SQRT1_2_F * display::halo_radius(face.glass) / face.size[Axis] * float(texture_extent(halo)[Axis]), FLT_EPSILON, widest / deviations);
    const float reach = metal::ceil(deviations * deviation);
    const float4 sum = fold(Steps<2U * uint(widest) + 1U>(2.0F * reach + 1.0F), float4(0.0F), [&](const uint index, const float4 held) {
        const float tap = float(index) - reach;
        const float weight = metal::exp(-0.5F * (tap / deviation) * (tap / deviation));
        const float2 center = float2(at) + 0.5F + (Axis == 0U ? float2(tap, 0.0F) : float2(0.0F, tap));
        return held + weight * float4(area_average(picture, center * step, step, bordered_texels).rgb, 1.0F);
    });
    halo.write(float4(sum.rgb / sum.a, 1.0F), at);
}

INSTANTIATE_KERNEL("display_halo_across", display_halo, 0U);
INSTANTIATE_KERNEL("display_halo_down", display_halo, 1U);

[[kernel]] void tube_beam(metal::texture2d<float, metal::access::write> beam [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    constant Display_tube& tube [[buffer(0)]]) {
    constexpr uint most_columns = 128U;
    const uint2 at = grid_position();
    const uint line = at.y % tube.lines;
    const float2 size = tube.screen.face.size;
    const float2 texels = float2(texture_extent(picture));
    const float2 place = (float2(at.x, line) + 0.5F) / float2(beam.get_width(), tube.lines);
    const float across = display::swept(&tube).x;
    const float pitch = across / texels.x;
    const float3 dark = display::spot_radius(&tube, float3(0.0F));
    const float3 error = display::landing(&tube, (place - 0.5F) * size, 0U);
    const float widest = display::widest_landing(&tube, error);
    const float stride = metal::max(metal::floor(0.25F * metal::min(dark.x, display::spot_radius(&tube, float3(1.0F)).x) / pitch), 1.0F);
    const float width = stride * pitch;
    const float reached = place.x * size.x - 0.5F * (size.x - across);
    const float first = metal::max(metal::floor((reached - widest) / width), 0.0F);
    const float last = metal::min(metal::ceil((reached + widest) / width), metal::ceil(texels.x / stride));
    const display::Beam landed = fold(Steps<most_columns>(last - first), display::Beam{}, [&](const uint index, const display::Beam held) {
        const float column = first + float(index);
        const float3 light = area_average(picture, float2((column + 0.5F) * stride, place.y * texels.y), float2(stride, texels.y / float(tube.lines))).rgb;
        const float3 reach = display::spot_radius(&tube, light);
        const float3 from = (reached - error - column * width) / reach;
        const float3 share = light * (display::spot_share(from) - display::spot_share(from - width / reach));
        return display::Beam{held.energy + share, held.radius + share * reach};
    });
    beam.write(float4(at.y < tube.lines ? landed.energy : safe_div(landed.radius, landed.energy, dark), 1.0F), at);
}

[[kernel]] void tube_face(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> beam [[texture(1)]],
    metal::texture2d<float> halo [[texture(2)]],
    metal::texture2d<float> prior [[texture(3)]],
    constant Display_tube& tube [[buffer(0)]],
    constant Display_view& view [[buffer(1)]]) {
    const uint2 at = grid_position();
    const Display_face face = tube.screen.face;
    const float2 extent = float2(texture_extent(output));
    const float2 pixel = float2(at) + 0.5F;
    const display::Sight sight = display::sighted(face, view, pixel, extent);
    const auto glow = [&](const float2 point) { return halo.sample(bordered, point / display::swept(&tube) + 0.5F, metal::level(0.0F)).rgb; };
    const auto half_of = [](const metal::texture2d<float> plane, const float2 place, const float row) { return plane.sample(smooth, float2(place.x, 0.5F * (place.y + row)), metal::level(0.0F)).rgb; };
    const auto landed = [&](const float2 place) { return display::Beam{half_of(beam, place, 0.0F), half_of(beam, place, 1.0F)}; };
    const auto older = [&](const float2 place, const display::Beam current) { return metal::is_null_texture(prior) ? current.energy : half_of(prior, place, 0.0F); };
    const float3 shown = display::within(face, sight.point) ? display::tube_light(&tube, view, sight, pixel.y / extent.y, landed, older, glow) : float3(0.0F);
    output.write(float4(display::housed(face, view, sight, shown, glow), 1.0F), at);
}

[[kernel]] void panel_face(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float> halo [[texture(2)]],
    metal::texture2d<float, metal::access::read> prior [[texture(3)]],
    constant Display_panel& panel [[buffer(0)]],
    constant Display_view& view [[buffer(1)]]) {
    const uint2 at = grid_position();
    const Display_face face = panel.screen.face;
    const float2 size = face.size;
    const float2 extent = float2(texture_extent(output));
    const float2 texels = float2(texture_extent(picture)) / size;
    const float2 pixel = float2(at) + 0.5F;
    const display::Sight sight = display::sighted(face, view, pixel, extent);
    const auto read = [&](const float2 center, const float2 reach, const bool older) { return area_average(older && !metal::is_null_texture(prior) ? prior : picture, center * texels, reach * texels).rgb; };
    const auto glow = [&](const float2 point) { return panel.screen.layout.indexed != 0U ? float3(0.0F) : halo.sample(bordered, point / size + 0.5F, metal::level(0.0F)).rgb; };
    const float3 shown = display::within(face, sight.point) ? display::panel_light(&panel, view, sight, pixel.y / extent.y, read) : float3(0.0F);
    output.write(float4(display::housed(face, view, sight, shown, glow), 1.0F), at);
}
