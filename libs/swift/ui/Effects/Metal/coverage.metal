#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/coverage.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Coverage_shown {
    shader_coverage record;

    auto operator()(const Site at) const -> half4 { return half4(half(covered(record, at.place(), [&] { return at.center(); }))); }
};

struct Picture_shown {
    half4 color;

    auto operator()(const Layer_site) const -> half4 { return color; }
};

// --- [COMPOSITION] ---------------------------------------------------------------------

template [[host_name("coverage")]] [[stitchable]] decltype(color_effect<Coverage_shown>) color_effect<Coverage_shown>;
template [[host_name("image_coverage")]] [[kernel]] decltype(image_effect<Coverage_shown>) image_effect<Coverage_shown>;

[[kernel]] void limited_image(const metal::texture2d<half, metal::access::write> output [[texture(0)]],
    const metal::texture2d<half> source [[texture(1)]],
    const metal::texture2d<half> image [[texture(2)]],
    const metal::texture2d<half, metal::access::read> picture [[texture(3)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    constant shader_limit& limit [[buffer(1)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const Layer_site at = texture_site(pixel, uint2(output.get_width(), output.get_height()), source, image, frame, nullptr, nullptr);
    output.write(limited(Picture_shown{picture.read(pixel)}, at, limit), pixel);
}
