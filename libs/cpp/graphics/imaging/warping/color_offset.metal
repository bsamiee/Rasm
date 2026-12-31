#include <metal_stdlib>

#include "graphics/imaging/camera/motion_blur.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#include "color_offset.h"

#pragma METAL fp math_mode(safe)

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_color_ways(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> radius [[texture(1)]],
    metal::texture2d<float> motion [[texture(2)]],
    metal::texture2d<float> share [[texture(3)]],
    constant imaging_color_offset& record [[buffer(0)]]) {
    const imaging_color_offset offset = record;
    const uint2 position = grid_position();
    const float2 at = graphics::shading::sample_position(position);
    const float2 extent = float2(texture_extent(output));
    const graphics::shading::Motion moved = graphics::shading::Motion_reader::over(motion, offset.motion, extent)(at, offset.trail);
    const float2 parted = offset.focus * read_or(radius, position, float4(0.0F)).r * bearing(offset.direction);
    output.write(float4(sampled_or(share, at / extent, float4(1.0F)).r * (parted + moved.confidence * moved.offset), 0.0F, 0.0F), position);
}

[[kernel]] void imaging_color_offset_shown(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> picture [[texture(1)]],
    metal::texture2d<float> ways [[texture(2)]],
    metal::texture2d<float, metal::access::read> choices [[texture(3)]],
    metal::texture2d<float, metal::access::read> radius [[texture(4)]],
    constant imaging_color_offset& record [[buffer(0)]],
    constant shading_motion_field& field [[buffer(1)]],
    constant imaging_motion_tiles& tiles [[buffer(2)]]) {
    struct Blur_order {
        metal::texture2d<float, metal::access::read> radius;

        auto operator()(const float2 at) const -> float { return metal::is_null_texture(radius) ? 0.0F : clamped(radius, int2(at)).r; }
    };

    constexpr float apart MEANING("Pixels of blur between two surfaces of which one hides the other") = 0.5F;
    const uint2 position = grid_position();
    const float2 at = graphics::shading::sample_position(position);
    const Moving_picture<Blur_order> moving{picture, graphics::shading::Motion_reader::over(ways, field, float2(texture_extent(output))), choices, {radius}, tiles, apart};
    const float2 own = moving.velocity(at).offset;
    const auto laid = [&](const float offset) {
        const Moved_light seen = moving.seen(at, own, offset);
        return seen.light + (seen.share < 1.0F ? (1.0F - seen.share) * moving.uncovered(at, own, offset) : float4(0.0F));
    };
    const float3 offsets(record.offsets);
    const float4 red = laid(offsets.r);
    const float4 green = laid(offsets.g);
    const float4 blue = laid(offsets.b);
    output.write(float4(red.r, green.g, blue.b, metal::max3(red.a, green.a, blue.a)), position);
}
