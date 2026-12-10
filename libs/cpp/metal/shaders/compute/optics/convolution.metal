#include <metal_stdlib>

#include "metal/shaders/compute/optics/convolution.h"
#include "metal/shaders/shared/sampling.h"
#include "metal/shaders/shared/shader_types.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constexpr constant uint convolution_tile_cap = 1024U;

static_assert(convolution_tile_cap * sizeof(float4) <= 16384U, "Convolution tile exceeds 16KB budget");

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel, max_total_threads_per_threadgroup(256)]] void convolution_tiled(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                                                          metal::texture2d<float, metal::access::read> input [[texture(1)]],
                                                                          constant Convolution& parameters [[buffer(0)]],
                                                                          constant rasm_metal_grid_origin& origin [[buffer(1)]],
                                                                          const device float* weights [[buffer(2)]],
                                                                          const uint2 within [[thread_position_in_grid]],
                                                                          const uint2 local [[thread_position_in_threadgroup]],
                                                                          const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 tile[convolution_tile_cap];
    const uint2 position = grid_position(within, origin);
    const bool inside = position.x < output.get_width() && position.y < output.get_height();
    const uint kernel_width = parameters.width;
    const uint kernel_height = parameters.height;
    const int2 shift = int2(parameters.origin_x, parameters.origin_y);
    const int2 group_origin = int2(position) - int2(local);
    const ulong tile_width = ulong(size.x) + ulong(kernel_width) - 1UL;
    const ulong tile_height = ulong(size.y) + ulong(kernel_height) - 1UL;
    const ulong tile_count = tile_width * tile_height;
    const bool valid_tile = kernel_width > 0U && kernel_height > 0U && size.x > 0U && size.y > 0U && tile_count <= ulong(convolution_tile_cap) && ulong(size.x) * ulong(size.y) <= 256UL;
    if (valid_tile) {
        const uint lane = local.y * size.x + local.x;
        const uint threads = size.x * size.y;
        const uint count = uint(tile_count);
        const uint row_stride = uint(tile_width);
        for (uint index = lane; index < count; index += threads) {
            const int2 sample_at = group_origin + shift + int2(int(index % row_stride), int(index / row_stride));
            tile[index] = texel(input, sample_at, parameters.across, parameters.down);
        }
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    }
    if (!inside) {
        return;
    }
    float4 sum = float4(0.0F);
    if (valid_tile) {
        const uint row_stride = uint(tile_width);
        for (uint ky = 0U; ky < kernel_height; ++ky) {
            const uint tile_row = (local.y + ky) * row_stride;
            const uint weight_row = ky * kernel_width;
            for (uint kx = 0U; kx < kernel_width; ++kx) {
                sum += tile[tile_row + local.x + kx] * weights[weight_row + kx];
            }
        }
    } else {
        for (uint ky = 0U; ky < kernel_height; ++ky) {
            const uint weight_row = ky * kernel_width;
            for (uint kx = 0U; kx < kernel_width; ++kx) {
                sum += texel(input, int2(position) + shift + int2(int(kx), int(ky)), parameters.across, parameters.down) * weights[weight_row + kx];
            }
        }
    }
    output.write(sum, position);
}

[[kernel]] void convolution(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                            metal::texture2d<float, metal::access::read> input [[texture(1)]],
                            constant Convolution& parameters [[buffer(0)]],
                            constant rasm_metal_grid_origin& origin [[buffer(1)]],
                            const device float* weights [[buffer(2)]],
                            const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    if (position.x >= output.get_width() || position.y >= output.get_height()) {
        return;
    }
    const uint kernel_width = parameters.width;
    const uint kernel_height = parameters.height;
    const int2 shift = int2(parameters.origin_x, parameters.origin_y);
    float4 sum = float4(0.0F);
    for (uint ky = 0U; ky < kernel_height; ++ky) {
        const uint weight_row = ky * kernel_width;
        for (uint kx = 0U; kx < kernel_width; ++kx) {
            sum += texel(input, int2(position) + shift + int2(int(kx), int(ky)), parameters.across, parameters.down) * weights[weight_row + kx];
        }
    }
    output.write(sum, position);
}
