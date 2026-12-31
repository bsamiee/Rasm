#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#include "slit_scan.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_slit_strips(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> before [[texture(2)]],
    constant imaging_slit_pass& pass [[buffer(0)]]) {
    const uint2 at = grid_position();
    const float2 way = float2(pass.way);
    const float2 across(-way.y, way.x);
    const float2 middle = graphics::shading::sample_position(at);
    const float2 slit = float2(pass.slit);
    const float2 place = slit + (middle.x - pass.within) * way + (pass.lowest + middle.y - metal::dot(across, slit)) * across;
    const auto added = [&] { return graphics::shading::inside_extent(place, texture_extent(picture)) ? picture.sample(edge_linear, place) : float4(NAN); };
    const auto held = [&] { return metal::is_null_texture(before) ? float4(NAN) : before.read(uint2(at.x - pass.added, at.y)); };
    output.write(at.x < pass.added ? added() : held(), at);
}

[[kernel]] void imaging_slit_scan_shown(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> picture [[texture(1)]],
    metal::texture2d<float> strips [[texture(2)]],
    constant imaging_slit_pass& pass [[buffer(0)]]) {
    const uint2 at = grid_position();
    const float2 point = graphics::shading::sample_position(at);
    const float2 way = float2(pass.way);
    const float past = metal::dot(way, point - float2(pass.slit)) + pass.opened;
    const float4 own = picture.sample(edge_linear, point);
    const auto scanned = [&] {
        const float4 strip = strips.sample(edge_linear, float2(past, metal::dot(float2(-way.y, way.x), point) - pass.lowest));
        return present(strip) ? strip : own;
    };
    output.write(past < 0.0F ? picture.sample(edge_linear, point + pass.opened * way) : past < pass.band + pass.opened ? scanned() : own, at);
}
