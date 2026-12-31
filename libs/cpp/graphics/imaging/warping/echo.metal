#include <metal_stdlib>

#include "data/parameters/vectors.h"
#include "graphics/imaging/color/measures.h"
#include "graphics/imaging/masks/selection.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#include "echo.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Echo_layer {
    shading_texture_table picture;
};

namespace {

struct Exposure {
    float4 light;
    float2 place;
    float share;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto keyed(const thread imaging_echo& echo, const float4 pixel) -> float {
    const imaging_key key{
        0U,
        echo.key == imaging_echo_key_hue ? imaging_measure_hue : imaging_measure_light,
        shading_color_alpha_premultiplied,
        {echo.light},
        0U,
        echo.outside != 0U ? imaging_key_answer_outside : imaging_key_answer_window,
        echo.low,
        echo.high,
        echo.softness
    };
    const auto value = [&] { return echo.key == imaging_echo_key_color ? metal::distance(unpremultiply(pixel).rgb, float3(echo.color)) : key.level(pixel); };
    return echo.key == imaging_echo_key_all ? 1.0F : key.answered(value(), key.softness);
}

auto coded(const constant imaging_echo& echo) -> bool { return echo.delay > 0U && echo.format == imaging_echo_format_byte; }

auto laid(const thread imaging_echo& echo, const float4 under, const float4 copy, const float share) -> float4 {
    const auto joined = [&](const shading_blend_mode mode, const shading_blend_operator operation) {
        const shading_blend_settings settings{mode, shading_blend_space_scene_linear, 1.0F, 0.18F, 0.0F, echo.light};
        return composite(settings, operation, under, packed_layer(copy), share);
    };
    switch (echo.blend) {
    case imaging_echo_blend_lightest:
        return joined(shading_blend_mode_lighter_color, shading_blend_operator_source_over);
    case imaging_echo_blend_darkest:
        return joined(shading_blend_mode_darker_color, shading_blend_operator_source_over);
    case imaging_echo_blend_sum:
        return joined(shading_blend_mode_normal, shading_blend_operator_plus);
    case imaging_echo_blend_nearest:
        return source_over(copy * share, under);
    }
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_echo_shown(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    constant imaging_echo& stated [[buffer(0)]],
    constant packed_float3x2& step [[buffer(1)]],
    const device Echo_layer* layers [[buffer(2)]],
    constant uint& count [[buffer(3)]]) {
    const uint2 at = grid_position();
    const float2 extent = float2(texture_extent(picture));
    const float4 now = picture.read(at);
    imaging_echo echo = stated;
    echo.light = metal::any(metal::abs(float3(stated.light)) > 0.0F) ? stated.light : packed_float3(luminance_weights());
    const bool encoded = coded(stated);
    const bool nearest = count > 0U && echo.blend == imaging_echo_blend_nearest;
    const metal::float3x2 moved = transform(step);
    const Exposure first{nearest ? float4(0.0F) : now, graphics::shading::sample_position(at), 1.0F};
    const Exposure result = fold(Steps<uint(imaging_echo_most_pictures) - 1U>(count), first, [&](const uint index, const Exposure held) {
        const float2 place = moved * float3(held.place, 1.0F);
        const auto earlier = layers[index].picture;
        const float2 texel = place * (float2(texture_extent(earlier)) / extent);
        const auto light = [&](const float4 kept) { return encoded ? float4(srgb_decoded(kept.rgb), kept.a) : kept; };
        const float4 copy = bilinear(earlier, texel, shading_texture_wrap_transparent_black, shading_texture_wrap_transparent_black, float2(0.0F), light);
        const float share = held.share * echo.decay;
        return Exposure{laid(echo, held.light, copy, share * keyed(echo, copy)), place, share};
    });
    output.write(nearest ? source_over(now, result.light) : result.light, at);
}

[[kernel]] void imaging_echo_returned(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> shown [[texture(1)]], constant imaging_echo& echo [[buffer(0)]]) {
    const uint2 at = grid_position();
    const uint2 size = texture_extent(shown);
    const auto kept = [&] {
        const uint2 extent = texture_extent(output);
        const float2 span = float2(size) / float2(extent);
        const float4 light = metal::all(size == extent) ? shown.read(at) : area_average(shown, graphics::shading::sample_position(at) * span, span);
        return coded(echo) ? float4(srgb_encoded(light.rgb), light.a) : light;
    };
    metal::is_null_texture(output) ? void() : output.write(kept(), at);
}
