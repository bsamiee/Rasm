#include <metal_stdlib>

#include "differences.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_difference_seen(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    const metal::texture2d<float> selection [[texture(2)]],
    const metal::texture2d<float> motion [[texture(3)]],
    const constant imaging_difference& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const uint2 extent = texture_extent(output);
    const float2 share = graphics::shading::sample_position(pixel) / float2(extent);
    const float compared = metal::saturate(sampled_or(selection, share, float4(1.0F)).r);
    const auto read = [&] {
        const auto flow = graphics::shading::Motion_reader::over(motion, shading_motion_field_displacement(1.0F), float2(extent));
        const float2 moved = share + flow.velocity(graphics::shading::sample_position(pixel)).offset / float2(extent);
        const float4 color = graphics::imaging::aligned(picture, transform(settings.alignment), moved, float2(extent));
        return compared * graphics::imaging::seen(display_decoded(color, settings.encoding));
    };
    output.write(Pixel_bounds::of(settings.region, extent).holds(pixel) && compared > 0.0F ? read() : float4(0.0F), pixel);
}

[[host_name("imaging_difference")]] [[kernel]] void difference(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> first [[texture(1)]],
    const metal::texture2d<float, metal::access::read> second [[texture(2)]],
    const constant imaging_difference& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const auto read = [&](const metal::texture2d<float, metal::access::read> picture) { return [=](const int2 shift) { return clamped(picture, int2(pixel) + shift); }; };
    const graphics::imaging::Step found = graphics::imaging::between(read(first), read(second), settings.reach);
    output.write(float4(metal::length(found.change), found.change.x, 0.0F, found.coverage), pixel);
}
