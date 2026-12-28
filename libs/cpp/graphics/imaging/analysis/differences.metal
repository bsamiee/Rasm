#include <metal_stdlib>

#include "differences.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_difference_seen(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    const constant imaging_difference& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const float2 extent = float2(texture_extent(output));
    const float2 size = float2(texture_extent(picture));
    const float2 place = transform(settings.alignment) * float3(shading::sample_position(pixel) / extent, 1.0F);
    const float2 footprint = size / extent;
    const auto read = [&] {
        const float4 color = metal::any(footprint > 1.0F) ? area_average(picture, place * size, metal::max(footprint, 1.0F)) : bilinear(picture, place * size);
        return differences::seen(display_decoded(color, settings.encoding));
    };
    output.write(metal::all(place >= 0.0F && place <= 1.0F) ? read() : float4(0.0F), pixel);
}

[[host_name("imaging_difference")]] [[kernel]] void difference(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> first [[texture(1)]],
    const metal::texture2d<float, metal::access::read> second [[texture(2)]],
    const constant imaging_difference& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const auto read = [&](const metal::texture2d<float, metal::access::read> picture) { return [=](const int2 shift) { return clamped(picture, int2(pixel) + shift); }; };
    const differences::Step found = differences::between(read(first), read(second), settings.reach);
    output.write(float4(metal::length(found.change), found.change.x, 0.0F, found.coverage), pixel);
}
