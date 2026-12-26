#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/blur.h"
#include "graphics/effects/coverage.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/sampling.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Coverage_preview {
    shader_coverage record;

    auto operator()(const Site at) const -> half4 {
        return half4(half(covered(record, at, [&] { return at.center(); })));
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_IMAGE_EFFECT("coverage", half4, Coverage_preview);

[[kernel]] void limited_image(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> source [[texture(1)]],
    const metal::texture2d<half> image [[texture(2)]],
    const metal::texture2d<float, metal::access::read> picture [[texture(3)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    constant shader_limit& limit [[buffer(1)]],
    constant metal_display_encoding& picture_encoding [[buffer(2)]],
    constant metal_display_encoding& destination [[buffer(3)]]) {
    const uint2 pixel = grid_position();
    const auto original = [&] { return source.read(pixel); };
    const Site site = texture_sample_site(pixel, texture_extent(output), frame, image);
    const float amount = limit_amount(limit, site, original);
    const float taken = blend_coverage(site, limit.blending, amount);
    const auto altered = [&] {
        const float4 color = picture.read(pixel);
        const bool replacing = replaces(limit.blending.mode);
        const auto joined = [&] {
            const float4 under = original();
            const float4 over = convert_display_encoding(color, picture_encoding, frame.encoding);
            return convert_display_encoding(crossfaded(under, replacing ? over : blended(frame.encoding, under, over, limit.blending), taken), frame.encoding, destination);
        };
        return replacing && taken == 1.0F ? convert_display_encoding(color, picture_encoding, destination) : joined();
    };
    output.write(taken > 0.0F ? altered() : convert_display_encoding(original(), frame.encoding, destination), pixel);
}

[[kernel]] void coverage_raster(const metal::texture2d<half, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> raster [[texture(1)]],
    constant shader_blur_raster& field [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const float2 extent = float2(texture_extent(output));
    output.write(half4(half(blur_raster_coverage(raster, shading::sample_position(pixel) / extent, extent, field))), pixel);
}
