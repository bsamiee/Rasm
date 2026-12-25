#include <metal_stdlib>

#include "graphics/imaging/relief/layering.h"
#include "graphics/shading/grid.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void relief_layering(metal::array<metal::texture2d<float, metal::access::write>, relief_planes> outputs [[texture(0)]],
    metal::array<metal::texture2d<float, metal::access::sample>, relief_planes> below [[texture(8)]],
    metal::array<metal::texture2d<float, metal::access::sample>, relief_planes> above [[texture(16)]],
    metal::texture2d<float, metal::access::read> offsets [[texture(24)]],
    metal::texture2d<float, metal::access::write> exposure [[texture(25)]],
    metal::texture2d<float, metal::access::read> exposure_below [[texture(26)]],
    metal::texture2d<float, metal::access::read> exposure_above [[texture(27)]],
    constant Relief_layering& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const float4 under = below[0].read(pixel);
    const float4 over = above[0].read(pixel);
    const float lift = settings.offset + (metal::is_null_texture(offsets) ? 0.0F : offsets.read(pixel).r);
    const float2 parting = surface_slope(above[0], settings.domain, pixel) - surface_slope(below[0], settings.domain, pixel);
    const auto [height, raised, contact] = layer_contact(settings, under.r, over.r + lift, parting);
    const float share = raised * over.a;
    outputs[0].write(float4(metal::mix(under.r, height, over.a), roughness_mixed(under.g, over.g, share), metal::mix(under.ba, over.ba, share)), pixel);
    each(Steps<relief_planes - 1U>(), [&](const uint index) {
        const uint plane = index + 1U;
        metal::is_null_texture(outputs[plane]) ? void() : outputs[plane].write(metal::mix(below[plane].read(pixel), above[plane].read(pixel), share), pixel);
    });
    const auto exposed = [&, contact = contact, share] {
        const auto sky = [&](const auto image) { return metal::is_null_texture(image) ? float4(0.0F, 0.0F, 1.0F, 1.0F) : image.read(pixel); };
        const float4 held = metal::mix(sky(exposure_below), sky(exposure_above), share);
        return float4(safe_normalize(held.xyz), held.w * metal::mix(1.0F, contact, over.a));
    };
    metal::is_null_texture(exposure) ? void() : exposure.write(exposed(), pixel);
}
