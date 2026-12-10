#include <metal_stdlib>

#include "metal/shaders/compute/optics/convolution.h"
#include "metal/shaders/shared/sampling.h"
#include "metal/shaders/shared/shader_types.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Effect>
inline auto gathered(const metal::texture2d<float, metal::access::read> input, const Convolution parameters, const int2 first, const uint2 span, const Effect effect) {
    const uint2 bounds = uint2(input.get_width(), input.get_height());
    const auto direct = [&](const uint y) { return [&, row = uint(first.y) + y](const uint x) { return input.read(uint2(uint(first.x) + x, row)); }; };
    const auto wrapped = [&](const uint y) {
        return [&, line = folded(parameters.down, float(first.y + int(y)), float(bounds.y), 0.5F)](const uint x) {
            return fetched(input, folded(parameters.across, float(first.x + int(x)), float(bounds.x), 0.5F), line);
        };
    };
    return metal::simd_all(metal::all(first >= 0) && metal::all(first + int2(span) <= int2(bounds))) ? effect(direct) : effect(wrapped);
}

template <typename Read>
inline auto convolved(const Read read, const uint2 extent, const device float* const weights) -> float4 {
    const auto row = [&](const auto& self, const float4 sum, const auto line, const uint2 tap) -> float4 {
        return tap.x < extent.x ? self(self, sum + line(tap.x) * weights[tap.y], line, tap + 1U) : sum;
    };
    const auto rows = [&](const auto& self, const float4 sum, const uint y) -> float4 { return y < extent.y ? self(self, row(row, sum, read(y), uint2(0U, y * extent.x)), y + 1U) : sum; };
    return rows(rows, float4(0.0F), 0U);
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
    threadgroup float4 tile[16384U / sizeof(float4)];
    const uint2 position = grid_position(within, origin);
    const uint2 extent = uint2(parameters.width, parameters.height);
    const uint2 span = size + extent - 1U;
    gathered(input, parameters, int2(position - local) + int2(parameters.origin_x, parameters.origin_y), span, [&](const auto read) {
        const auto load = [&](const auto& self, const uint2 at) -> void {
            if (metal::all(at < span)) {
                tile[at.y * span.x + at.x] = read(at.y)(at.x);
                self(self, metal::select(at + uint2(size.x, 0U), uint2(local.x, at.y + size.y), bool2(at.x + size.x >= span.x)));
            }
        };
        load(load, local);
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    output.write(convolved([&](const uint y) { return [&, base = (local.y + y) * span.x + local.x](const uint x) { return tile[base + x]; }; }, extent, weights), position);
}

[[kernel]] void convolution(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                            metal::texture2d<float, metal::access::read> input [[texture(1)]],
                            constant Convolution& parameters [[buffer(0)]],
                            constant rasm_metal_grid_origin& origin [[buffer(1)]],
                            const device float* weights [[buffer(2)]],
                            const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const uint2 extent = uint2(parameters.width, parameters.height);
    output.write(gathered(input, parameters, int2(position) + int2(parameters.origin_x, parameters.origin_y), extent, [&](const auto read) { return convolved(read, extent, weights); }), position);
}
