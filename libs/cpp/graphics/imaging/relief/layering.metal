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
    const auto given = [&](const auto image, const float4 absent) { return metal::is_null_texture(image) ? absent : image.read(pixel); };
    const float4 under = below[0].read(pixel);
    const float4 over = above[0].read(pixel);
    const float lifted = over.r + settings.offset + given(offsets, float4(0.0F)).r;
    const float gap = lifted - under.r;
    const float higher = metal::saturate(0.5F + gap / metal::max(settings.transition, FLT_MIN));
    const float shown = metal::mix(1.0F, higher, under.a);
    const float height = metal::mix(under.r, lifted, shown) + 0.5F * settings.transition * shown * (1.0F - shown);
    const float opacity = metal::mix(under.a, 1.0F, shown * over.a);
    const float laid = safe_div(over.a, metal::mix(under.a, 1.0F, over.a));
    const float share = safe_div(shown * over.a, opacity);
    const float2 squared = float2(under.g, over.g) * float2(under.g, over.g);
    const float roughness = metal::sqrt(metal::sqrt(metal::mix(squared.x * squared.x, squared.y * squared.y, share)));
    outputs[0].write(float4(metal::mix(under.r, height, laid), roughness, metal::mix(under.b, over.b, share), opacity), pixel);
    each(Steps<relief_planes - 1U>(), [&](const uint index) {
        const uint plane = index + 1U;
        metal::is_null_texture(outputs[plane]) ? void() : outputs[plane].write(metal::mix(below[plane].read(pixel), above[plane].read(pixel), share), pixel);
    });
    const auto shaded = [&] {
        const auto slope = [&](const auto image) { return metal::is_null_texture(image) ? float2(0.0F) : surface_slope(image, settings.domain, pixel); };
        const float rise = metal::max(0.0F, metal::length(slope(above[0]) + slope(offsets) - slope(below[0])) - metal::abs(gap) / settings.radius);
        return metal::mix(1.0F, 0.5F + 0.5F * metal::rsqrt(1.0F + rise * rise), under.a * over.a);
    };
    const auto exposed = [&] {
        const float4 open(0.0F, 0.0F, 1.0F, 1.0F);
        const float4 held = metal::mix(given(exposure_below, open), given(exposure_above, open), share);
        return float4(safe_normalize(held.xyz), held.w * (settings.radius > 0.0F ? shaded() : 1.0F));
    };
    metal::is_null_texture(exposure) ? void() : exposure.write(exposed(), pixel);
}
