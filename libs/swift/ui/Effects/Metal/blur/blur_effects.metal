#include <metal_stdlib>

#include "coverage.h"
#include "graphics/effects/blur.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void blur_import_source(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant shader_blur_import& source [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
    output.write(transfer_decoded(input.read(gid + source.origin), source.encoding), gid);
}

[[kernel]] void blur_resolve(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant shading_color_encoding& source [[buffer(0)]],
    constant shading_color_encoding& target [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float4 color = input.read(gid);
    output.write(transfer_encoded(float4(gamut_converted(color.rgb, source, target), color.a), target), gid);
}

[[kernel]] void bokeh_radius(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<half, metal::access::read> source [[texture(1)]],
    const metal::texture2d<half> image [[texture(2)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    constant shader_varying& radius [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float2 point = (float2(gid) + 0.5F) * frame.pixel;
    const float2 extent = float2(texture_extent(output)) * frame.pixel;
    const Site at{float4(0.0F, 0.0F, extent), point, frame.pixel, frame.encoding, image};
    const float spread = metal::abs(varied(radius, at, [&] { return source.read(gid); })) / frame.pixel;
    output.write(float4(spread), gid);
}
