#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/coverage.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Coverage_shown {
    shader_coverage record;

    auto operator()(const Site at) const -> half4 {
        return half4(half(covered(record, at.place(), [&] { return at.center(); })));
    }
};

// --- [COMPOSITION] ---------------------------------------------------------------------

INSTANTIATE_IMAGE_EFFECT("coverage", color_effect, Coverage_shown);

[[kernel]] void limited_image(const metal::texture2d<half, metal::access::write> output [[texture(0)]],
    const metal::texture2d<half> source [[texture(1)]],
    const metal::texture2d<half> image [[texture(2)]],
    const metal::texture2d<half, metal::access::read> picture [[texture(3)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    constant shader_limit& limit [[buffer(1)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const Layer_site at = texture_layer_site(pixel, uint2(output.get_width(), output.get_height()), source, {}, frame, nullptr, nullptr);
    output.write(limited([&](const Layer_site) { return picture.read(pixel); }, at, share_of(at, limit, image)), pixel);
}
