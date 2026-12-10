#include <metal_stdlib>

#include "metal/shaders/compute/optics/convolution.h"
#include "metal/shaders/shared/sampling.h"
#include "metal/shaders/shared/shader_types.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel, max_total_threads_per_threadgroup(256)]] void convolution_tiled(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                                                          metal::texture2d<float, metal::access::read> input [[texture(1)]],
                                                                          constant Convolution& parameters [[buffer(0)]],
                                                                          constant rasm_metal_grid_origin& origin [[buffer(1)]],
                                                                          const device float* weights [[buffer(2)]],
                                                                          const uint2 within [[thread_position_in_grid]],
                                                                          const uint2 local [[thread_position_in_threadgroup]],
                                                                          const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 tile[16384U / sizeof(float4)];
    const uint2 position = grid_position(within, origin);
    const uint2 extent = uint2(parameters.width, parameters.height);
    const uint2 span = size + extent - 1U;
    const int2 first = int2(position) - int2(local) + int2(parameters.origin_x, parameters.origin_y);
    const auto load = [&](const auto& self, const uint index) -> void {
        if (index < span.x * span.y) {
            tile[index] = texel(input, first + int2(uint2(index % span.x, index / span.x)), parameters.across, parameters.down);
            self(self, index + size.x * size.y);
        }
    };
    load(load, local.y * size.x + local.x);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const auto summed = [&](const auto& self, const float4 sum, const uint2 at) -> float4 {
        const uint2 next = metal::select(at + uint2(1U, 0U), uint2(0U, at.y + 1U), bool2(at.x + 1U == extent.x));
        return metal::all(at < extent) ? self(self, sum + tile[(local.y + at.y) * span.x + local.x + at.x] * weights[at.y * extent.x + at.x], next) : sum;
    };
    output.write(summed(summed, float4(0.0F), uint2(0U)), position);
}

[[kernel]] void convolution(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                            metal::texture2d<float, metal::access::read> input [[texture(1)]],
                            constant Convolution& parameters [[buffer(0)]],
                            constant rasm_metal_grid_origin& origin [[buffer(1)]],
                            const device float* weights [[buffer(2)]],
                            const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const uint2 extent = uint2(parameters.width, parameters.height);
    const int2 first = int2(position) + int2(parameters.origin_x, parameters.origin_y);
    const auto summed = [&](const auto& self, const float4 sum, const uint2 at) -> float4 {
        const uint2 next = metal::select(at + uint2(1U, 0U), uint2(0U, at.y + 1U), bool2(at.x + 1U == extent.x));
        return metal::all(at < extent) ? self(self, sum + texel(input, first + int2(at), parameters.across, parameters.down) * weights[at.y * extent.x + at.x], next) : sum;
    };
    output.write(summed(summed, float4(0.0F), uint2(0U)), position);
}
