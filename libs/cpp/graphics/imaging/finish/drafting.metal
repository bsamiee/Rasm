#include <metal_stdlib>

#include "graphics/imaging/finish/drafting.h"
#include "graphics/imaging/finish/enhancement.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/sampling.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void surface_print(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<float, metal::access::read> shade [[texture(3)]],
    const constant Surface_print& settings [[buffer(0)]]) {
    const uint2 p = grid_position();
    const auto light = [&] { return metal::dot(unpremultiply_translucent(shade.read(p)).rgb, float3(settings.luminance)); };
    output.write(shading::surface_print<metal_hatch_filter_code_area>(
                     positions, normals, p, light, settings.has_normals != 0U, settings.mark(), settings.style, settings.cross, settings.paper, settings.ink, settings.projection),
        p);
}

[[kernel]] void isoline_band(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> scalar [[texture(1)]],
    const metal::texture2d<float, metal::access::read> labels [[texture(2)]],
    const metal::texture2d<float, metal::access::read> ramp [[texture(3)]],
    const constant Isoline_band& settings [[buffer(0)]]) {
    const uint2 p = grid_position();
    const auto at = [&](const int2 offset) {
        constexpr metal_wrap_mode_code outside = metal_wrap_mode_code_black;
        const float4 sample = texel(scalar, int2(p) + offset, outside, outside);
        return float2(sample[settings.channel], sample.a);
    };
    const auto gap = [&] {
        constexpr metal_wrap_mode_code edge = metal_wrap_mode_code_clamp;
        const uint2 frame = texture_extent(output);
        const uint2 mask = texture_extent(labels);
        return metal::any(mask > frame)    ? enhancement::pyramid_reduced(labels, frame, p, enhancement::Pyramid_reduction::average).r
               : metal::all(mask == frame) ? labels.read(p).r
                                           : bilinear(labels, (float2(p) + 0.5F) * (float2(mask) / float2(frame)), edge, edge).r;
    };
    output.write(shading::isoline_band(at, ramp, settings.style, settings.range, settings.origin, settings.index_width, settings.ink, gap), p);
}
