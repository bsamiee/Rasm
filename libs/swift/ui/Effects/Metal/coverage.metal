#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/coverage.h"

#pragma METAL fp math_mode(relaxed)

// --- [MODELS] --------------------------------------------------------------------------

struct Coverage_shown {
    shader_coverage record;

    auto operator()(const Site at) const -> half4 {
        return half4(half(covered(record, at.place(), [&] { return at.center(); })));
    }
};

struct Picture_shown {
    half4 color;

    auto operator()(const Layer_site) const -> half4 { return color; }
};

// --- [COMPOSITION] ---------------------------------------------------------------------

INSTANTIATE_EFFECT("coverage", color_effect, Coverage_shown);
INSTANTIATE_KERNEL("image_coverage", image_effect, Coverage_shown);

[[kernel]] void limited_image(const metal::texture2d<half, metal::access::write> output [[texture(0)]],
    const metal::texture2d<half> source [[texture(1)]],
    const metal::texture2d<half> image [[texture(2)]],
    const metal::texture2d<half, metal::access::read> picture [[texture(3)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    constant shader_limit& limit [[buffer(1)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const Layer_site at = texture_layer_site(pixel, uint2(output.get_width(), output.get_height()), source, {}, frame, nullptr, nullptr);
    output.write(limited(Picture_shown{picture.read(pixel)}, at, share_of(at, limit, image)), pixel);
}
