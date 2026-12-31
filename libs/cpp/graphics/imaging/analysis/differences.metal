#include <metal_stdlib>

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#include "differences.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool difference_down [[function_constant(imaging_difference_constant_down)]];

// --- [TYPES] ---------------------------------------------------------------------------

struct Response {
    float4 color;
    float4 features;
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto opponent(const float4 light) -> float4 {
    const metal::float3x3 basis = transform(shading_color_gamut_rec709.to_xyz);
    const float3 xyz = basis * light.rgb / (basis * float3(1.0F));
    return float4(xyz.y, xyz.x - xyz.y, xyz.y - xyz.z, light.a);
}

inline auto perceived(const float4 color, const float coverage) -> float4 {
    const float3 white = transform(shading_color_gamut_rec709.to_xyz) * float3(1.0F);
    const float3 xyz = color.x + float3(color.y, 0.0F, -color.z - color.w);
    return graphics::imaging::seen(float4(transform(shading_color_gamut_rec709.from_xyz) * (white * xyz), coverage));
}

}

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
        const float4 light = display_decoded(color, settings.encoding);
        return compared * (settings.pixels_per_degree > 0.0F ? opponent(light) : graphics::imaging::seen(light));
    };
    output.write(Pixel_bounds::of(settings.region, extent).holds(pixel) && compared > 0.0F ? read() : float4(0.0F), pixel);
}

[[kernel]] void imaging_difference_filtered(const metal::texture2d<float, metal::access::write> colors [[texture(0)]],
    const metal::texture2d<float, metal::access::write> features [[texture(1)]],
    const metal::texture2d<float, metal::access::read> lines [[texture(2)]],
    const metal::texture2d<float, metal::access::read> details [[texture(3)]],
    const metal::texture2d<float, metal::access::read> source [[texture(4)]],
    constant Response* const taps [[buffer(0)]],
    const constant uint& radius [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const int2 axis(!difference_down, difference_down);
    const Response sum = fold(Steps<imaging_difference_most_density>(2U * radius + 1U), Response{}, [&](const uint index, const Response held) {
        const int2 at = int2(pixel) + axis * (int(index) - int(radius));
        const float4 light = clamped(lines, at);
        const Response tap = taps[index];
        const auto vertical = [&] {
            const float3 line = clamped(details, at).xyz;
            return float4(line.yz * tap.features.x, tap.features.yz * line.x);
        };
        return Response{held.color + tap.color * (difference_down ? light : light.xyzz), held.features + (difference_down ? vertical() : float4(tap.features.xyz * light.x, 0.0F))};
    });
    const auto seen = [&] {
        const float alpha = source.read(pixel).a;
        return alpha > 0.0F ? perceived(sum.color, alpha) : float4(0.0F);
    };
    colors.write(difference_down ? seen() : sum.color, pixel);
    features.write(difference_down ? float4(metal::length(sum.features.xz), metal::length(sum.features.yw), 0.0F, 0.0F) : sum.features, pixel);
}

[[host_name("imaging_difference")]] [[kernel]] void difference(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> first [[texture(1)]],
    const metal::texture2d<float, metal::access::read> second [[texture(2)]],
    const metal::texture2d<float, metal::access::read> first_detail [[texture(3)]],
    const metal::texture2d<float, metal::access::read> second_detail [[texture(4)]],
    const constant imaging_difference& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const Pixel_bounds bounds = Pixel_bounds::of(settings.region, texture_extent(output));
    const auto read = [&](const metal::texture2d<float, metal::access::read> picture) {
        return [=](const int2 shift) { return picture.read(uint2(metal::clamp(int2(pixel) + shift, int2(bounds.first), int2(bounds.end) - 1))); };
    };
    const graphics::imaging::Step found = bounds.holds(pixel) ? graphics::imaging::between(read(first), read(second), settings.reach) : graphics::imaging::Step{};
    const auto contrast = [&] {
        const float2 features = metal::abs(first_detail.read(pixel).xy - second_detail.read(pixel).xy);
        return metal::sqrt(metal::saturate(metal::max(features.x, features.y) * metal::rsqrt(2.0F)));
    };
    const float feature = settings.pixels_per_degree > 0.0F ? contrast() : 0.0F;
    const float distance = metal::length(found.change);
    const float error = feature > 0.0F && distance > 0.0F && distance < 1.0F ? metal::powr(distance, 1.0F - feature) : distance;
    output.write(bounds.holds(pixel) && found.coverage > 0.0F ? float4(error, found.change.x, feature, found.coverage) : float4(0.0F), pixel);
}
