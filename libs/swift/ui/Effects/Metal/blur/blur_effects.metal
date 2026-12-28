#include <metal_stdlib>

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
