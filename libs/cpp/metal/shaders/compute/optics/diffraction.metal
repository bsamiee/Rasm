#include <metal_stdlib>

#include "metal/shaders/compute/optics/filtering.h"
#include "metal/shaders/shared/iris.h"
#include "metal/shaders/shared/shader_types.h"

// --- [TYPES] ---------------------------------------------------------------------------

using Read = metal::texture2d<float, metal::access::read>;
using Write = metal::texture2d<float, metal::access::write>;

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto energy(const Read spectrum, const int grid, const float2 point) -> float {
    const float2 base = metal::floor(point);
    const float2 share = point - base;
    const int2 remainder = int2(metal::fmod(base, float2(grid)));
    const int2 first = metal::select(remainder, remainder + grid, remainder < 0);
    const int2 last = metal::select(first + 1, int2(0), first == grid - 1);
    const auto column = [&](const int across) -> float2 {
        const int3 at = int3(across, first.y, last.y);
        const int3 stored = metal::select(at, grid - at, at != 0 && across > grid / 2);
        return float2(spectrum.read(uint2(stored.xy)).r, spectrum.read(uint2(stored.xz)).r);
    };
    const float2 rows = metal::mix(column(first.x), column(last.x), share.x);
    return metal::mix(rows.x, rows.y, share.y);
}

inline auto diffracted(const Read spectrum, const float scale, const float2 offset) -> float {
    const int grid = int(spectrum.get_height());
    const float2 reach = metal::select(scale * offset, float2(0.0F), offset == 0.0F);
    const float2 window = reach / float(grid);
    const float2 lobes = metal::select(metal::sinpi(window) / (M_PI_F * window), float2(1.0F), window == 0.0F);
    const float amplitude = lobes.x * lobes.y;
    return metal::all(metal::isfinite(reach)) ? energy(spectrum, grid, float(grid / 2) + reach) * (amplitude * amplitude) : 0.0F;
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void diffraction_iris(Write output [[texture(0)]], constant Diffraction_iris_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 corner = float2(int2(position) - parameters.side / 2);
    const float sign = 1.0F - 2.0F * float((position.x + position.y) % 2U);
    output.write(float4(sign * iris_mass(parameters.iris, float(parameters.side) / (2.0F * parameters.iris.circumradius), 0.0F, float4(corner, corner + 1.0F), parameters.rule)), position);
}

[[kernel]] void diffraction_lines(Write output [[texture(0)]],
                                  Read spectrum [[texture(1)]],
                                  constant Diffraction_lines& parameters [[buffer(0)]],
                                  constant rasm_metal_grid_origin& origin [[buffer(1)]],
                                  const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const int2 size = int2(parameters.block.width, parameters.block.height);
    const int2 center = (size - 1) / 2;
    const float scale = parameters.scale / parameters.matching.read(uint2(position.x, 0)).w;
    const auto swept = [&](const thread auto& self, const int2 at, const float sum) -> float {
        const int2 next = metal::select(at + int2(1, 0), int2(0, at.y + int(output.get_height())), bool2(at.x == size.x - 1));
        return metal::all(at < size) ? self(self, next, sum + diffracted(spectrum, scale, float2(at - center))) : sum;
    };
    output.write(float4(swept(swept, int2(0, int(position.y)), 0.0F)), position);
}

[[kernel]] void diffraction(Write output [[texture(0)]],
                            Read spectrum [[texture(1)]],
                            Read sums [[texture(2)]],
                            constant Diffraction_lines& parameters [[buffer(0)]],
                            constant rasm_metal_grid_origin& origin [[buffer(1)]],
                            const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const int2 at = int2(position) + int2(parameters.block.left, parameters.block.top);
    const int2 size = int2(parameters.block.width, parameters.block.height);
    const int2 offset = at - (size - 1) / 2;
    const uint rows = metal::select(0U, parameters.matching.get_width(), metal::all(at < size));
    const auto line = [&](const uint row) -> float3 {
        const float normalization = sums.read(uint2(row, 0)).r;
        const float4 matching = parameters.matching.read(uint2(row, 0));
        return normalization > 0.0F ? matching.rgb * diffracted(spectrum, parameters.scale / matching.w, float2(offset)) / normalization : float3(0.0F);
    };
    const auto light = [&](const thread auto& self, const uint row, const float3 sum) -> float3 { return row < rows ? self(self, row + 1U, sum + line(row)) : sum; };
    output.write(float4(light(light, 0U, float3(0.0F)), float(metal::all(offset == 0))), position);
}

[[kernel]] void spectral_gain(Write output [[texture(0)]], constant Spectral_gain& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const int2 size = int2(parameters.width, parameters.height);
    const int2 at = int2(position);
    const float2 frequency = float2(metal::select(at, at - size, at > size / 2)) / float2(size);
    const float knee = 1.0F / parameters.scale;
    const float ratio = metal::length_squared(float3(frequency, knee)) / metal::length_squared(float2(1.0F / float(metal::max(size.x, size.y)), knee));
    output.write(float4(metal::select(metal::pow(ratio, -parameters.exponent / 4.0F), 0.0F, metal::all(at == 0)), parameters.coverage, 0.0F, 0.0F), position);
}
