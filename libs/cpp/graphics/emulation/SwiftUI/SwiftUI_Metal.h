#pragma once

#include <metal_stdlib>

namespace SwiftUI {

// --- [TYPES] ---------------------------------------------------------------------------

struct Layer {
    metal::texture2d<half> tex;
    float2 info[5];

    auto sample(const float2 at) const -> half4 {
        const float2 placed = metal::fma(at.x, info[0], metal::fma(at.y, info[1], info[2]));
        return tex.sample(metal::sampler(metal::filter::linear), metal::clamp(placed, info[3], info[4]));
    }
};

}
