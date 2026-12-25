#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/blur.h"
#include "graphics/effects/coverage.h"
#include "graphics/shading/sampling.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

struct Coverage_shown {
    shader_coverage record;

    auto operator()(const Site at) const -> half4 {
        return half4(half(covered(record, at, [&] { return at.center(); })));
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_IMAGE_EFFECT("coverage", half4, Coverage_shown);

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

[[kernel]] void coverage_raster(const metal::texture2d<half, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> raster [[texture(1)]],
    constant shader_blur_raster& field [[buffer(0)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const float2 extent = float2(texture_extent(output));
    output.write(half4(half(blur_raster_coverage(raster, shading::sample_position(pixel) / extent, extent, field))), pixel);
}
