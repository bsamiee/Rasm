#include "drafting.h"
#include "graphics/effects/drawing.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void surface_print(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<float, metal::access::read> shade [[texture(3)]],
    const constant Surface_print& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float light = metal::dot(unpremultiply(shade.read(p)).rgb, float3(settings.luminance));
    const auto style = settings.dots != 0U ? viewport::Surface_mark::dots : viewport::Surface_mark::hatch;
    output.write(viewport::surface_print(positions, normals, p, light, style, settings.style, settings.cross, settings.paper, settings.ink), p);
}

[[kernel]] void isoline_band(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> scalar [[texture(1)]],
    const metal::texture2d<float, metal::access::read> labels [[texture(2)]],
    const metal::texture2d<float, metal::access::read> ramp [[texture(3)]],
    const constant Isoline_band& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const auto field = [&](const int2 offset) {
        const float4 texel = clamped(scalar, int2(p) + offset);
        return float2(texel[settings.channel], texel.a);
    };
    const float gap = clamped(labels, int2(p)).r;
    output.write(viewport::isoline_band(field, ramp, settings.style, settings.range, settings.origin, settings.index_width, settings.ink, gap), p);
}
