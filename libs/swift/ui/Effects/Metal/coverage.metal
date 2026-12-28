#include <metal_stdlib>

#include "callable.h"
#include "coverage.h"
#include "graphics/effects/blur.h"
#include "graphics/effects/coverage.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Coverage_preview {
    shader_coverage record;

    auto operator()(const Site at) const -> float4 {
        return float4(covered(record, at, [&] { return at.center(); }));
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_NAMED_VIEW("coverage", Coverage_preview);
INSTANTIATE_NAMED_EFFECT("image_coverage", Coverage_preview);

[[kernel]] void limited_image(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> source [[texture(1)]],
    const metal::texture2d<half> image [[texture(2)]],
    const metal::texture2d<float, metal::access::read> picture [[texture(3)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    constant shader_limit& limit [[buffer(1)]],
    constant shading_color_encoding& picture_encoding [[buffer(2)]],
    constant shading_color_encoding& destination [[buffer(3)]]) {
    const uint2 pixel = grid_position();
    const auto original = [&] { return source.read(pixel); };
    const Site site = texture_site(pixel, texture_extent(output), frame, image);
    const float amount = limit_amount(limit, site, original);
    const float taken = dissolved_share(site, limit.blending, amount);
    const auto altered = [&] {
        const float4 color = picture.read(pixel);
        const auto joined = [&] {
            const float4 over = convert_display_encoding(color, picture_encoding, frame.encoding);
            return convert_display_encoding(effect_mixed(frame.encoding, limit.blending, original(), over, taken), frame.encoding, destination);
        };
        return replaces(limit.blending.mode) && taken == 1.0F ? convert_display_encoding(color, picture_encoding, destination) : joined();
    };
    output.write(taken > 0.0F ? altered() : convert_display_encoding(original(), frame.encoding, destination), pixel);
}

[[kernel]] void effect_share(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> source [[texture(1)]],
    const metal::texture2d<float> picture [[texture(2)]],
    const metal::texture2d<float> mask [[texture(3)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    constant shader_varying& number [[buffer(1)]],
    constant shader_varying& limit [[buffer(2)]]) {
    const uint2 pixel = grid_position();
    const auto content = [&] { return source.read(pixel); };
    const auto shared = [&](const shader_varying followed, const metal::texture2d<float> image) {
        return followed.least == 1.0F ? followed.value : varied(followed, texture_site(pixel, texture_extent(output), frame, image), content);
    };
    output.write(float4(shared(number, picture) * shared(limit, mask)), pixel);
}

[[kernel]] void coverage_raster(
    const metal::texture2d<half, metal::access::write> output [[texture(0)]], const metal::texture2d<float> raster [[texture(1)]], constant shader_blur_raster& field [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const float2 extent = float2(texture_extent(output));
    output.write(half4(half(blur_raster_coverage(raster, shading::sample_position(pixel) / extent, extent, field))), pixel);
}
