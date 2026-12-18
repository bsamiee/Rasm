#include <metal_stdlib>

#include "graphics/effects/viewport_operations.h"
#include "graphics/imaging/finish/drafting.h"
#include "graphics/shading/lines.h"
#include "graphics/shading/sampling.h"

#pragma METAL fp math_mode(relaxed)

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void surface_print(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<float, metal::access::read> shade [[texture(3)]],
    const constant Surface_print& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const auto light = [&] { return metal::dot(unpremultiply(shade.read(p)).rgb, float3(settings.luminance)); };
    const auto mark = settings.dots != 0U ? metal_surface_mark_code_dots : metal_surface_mark_code_hatch;
    output.write(shading::surface_print<metal_hatch_filter_code_area>(
                     positions, normals, p, light, settings.has_normals != 0U, mark, settings.style, settings.cross, settings.paper, settings.ink, settings.projection),
        p);
}

[[kernel]] void isoline_band(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> scalar [[texture(1)]],
    const metal::texture2d<float, metal::access::read> labels [[texture(2)]],
    const metal::texture2d<float, metal::access::read> ramp [[texture(3)]],
    const constant Isoline_band& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const int2 extent = int2(texture_extent(scalar));
    const auto at = [&](const int2 offset) {
        const int2 point = int2(p) + offset;
        const float4 texel = metal::all(point >= 0 && point < extent) ? scalar.read(uint2(point)) : float4(0.0F);
        return float2(texel[settings.channel], texel.a);
    };
    const auto gap = [&] { return clamped(labels, int2(p)).r; };
    output.write(shading::isoline_band(at, ramp, settings.style, settings.range, settings.origin, settings.index_width, settings.ink, gap), p);
}
