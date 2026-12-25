#include <metal_stdlib>

#include "graphics/imaging/analysis/optical_flow.h"
#include "graphics/shading/grid.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void optical_flow(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> reference [[texture(1)]],
    metal::texture2d<float> target [[texture(2)]],
    metal::texture2d<float> coarse [[texture(3)]],
    constant Optical_flow& settings [[buffer(0)]]) {
    const uint2 id = grid_position();
    output.write(flow_matching::matched(reference, target, coarse, settings, id), id);
}

[[kernel]] void flow_agreement(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> forward [[texture(1)]],
    metal::texture2d<float> backward [[texture(2)]],
    constant Flow_agreement& settings [[buffer(0)]]) {
    const uint2 id = grid_position();
    output.write(flow_matching::agreed(forward, backward, settings, id), id);
}

[[kernel]] void interpolated_frame(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> first [[texture(1)]],
    metal::texture2d<float> second [[texture(2)]],
    metal::texture2d<float, metal::access::read> forward [[texture(3)]],
    metal::texture2d<float, metal::access::read> backward [[texture(4)]],
    metal::texture2d<float, metal::access::read> first_maximum [[texture(5)]],
    metal::texture2d<float, metal::access::read> second_maximum [[texture(6)]],
    constant Interpolated_frame& settings [[buffer(0)]]) {
    const uint2 id = grid_position();
    const float2 at = shading::sample_position(id);
    const auto seen =
        [&](const metal::texture2d<float> picture, const metal::texture2d<float, metal::access::read> motion, const metal::texture2d<float, metal::access::read> maximum, const float moment) {
            return shading::Moving_picture<flow_matching::Flat_depth>{picture, motion, maximum, {}, 0.0F, settings.reach, moment, settings.tile}.seen(at, -moment);
        };
    const shading::Seen before = seen(first, forward, first_maximum, settings.moment);
    const shading::Seen after = seen(second, backward, second_maximum, 1.0F - settings.moment);
    const float2 weight = (float2(before.share, after.share) + FLT_EPSILON) * float2(1.0F - settings.moment, settings.moment);
    output.write(metal::float2x4(before.color, after.color) * weight / (weight.x + weight.y), id);
}
