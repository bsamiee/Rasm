#include <metal_stdlib>

#include "metal/shaders/compute/optics/filtering.h"
#include "metal/shaders/shared/iris.h"
#include "metal/shaders/shared/shader_types.h"

// --- [TYPES] ---------------------------------------------------------------------------

using Read = metal::texture2d<float, metal::access::read>;
using Write = metal::texture2d<float, metal::access::write>;

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto axes(const Read spectrum) {
    return [grid = float(spectrum.get_height()), middle = float(spectrum.get_height() / 2U), inverse = 1.0F / float(spectrum.get_height())](const float scale, const int offset) -> float3 {
        const float reach = metal::select(scale * float(offset), 0.0F, offset == 0);
        const float window = reach * inverse;
        const float lobe = metal::select(metal::sinpi(window) / (M_PI_F * window), 1.0F, window == 0.0F);
        const float point = middle + reach;
        const float base = metal::floor(point);
        return float3(lobe * lobe, point - base, metal::fmod(base, grid));
    };
}

inline auto diffracted(const Read spectrum) {
    return [spectrum, grid = int(spectrum.get_height())](const float3 across, const float3 down) -> float {
        const int2 remainder = int2(float2(across.z, down.z));
        const int2 first = metal::select(remainder, remainder + grid, remainder < 0);
        const int2 last = metal::select(first + 1, int2(0), first == grid - 1);
        const auto column = [&](const int x) -> float2 {
            const int3 at = int3(x, first.y, last.y);
            const int3 stored = metal::select(at, grid - at, at != 0 && x > grid / 2);
            return float2(spectrum.read(uint2(stored.xy)).r, spectrum.read(uint2(stored.xz)).r);
        };
        const auto energy = [&] {
            const float2 rows = metal::mix(column(first.x), column(last.x), across.y);
            return metal::mix(rows.x, rows.y, down.y);
        };
        const float lobes = across.x * down.x;
        return metal::isfinite(lobes) ? energy() * lobes : 0.0F;
    };
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void diffraction_iris(Write output [[texture(0)]], constant Diffraction_iris_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const int side = int(output.get_width());
    const float2 corner = float2(int2(position) - side / 2);
    const float sign = 1.0F - 2.0F * float((position.x + position.y) % 2U);
    output.write(float4(sign * iris_mass(parameters.iris, float(side) / (2.0F * parameters.iris.circumradius), 0.0F, float4(corner, corner + 1.0F), parameters.rule)), position);
}

[[kernel]] void diffraction_lines(Write output [[texture(0)]],
                                  Read spectrum [[texture(1)]],
                                  constant Diffraction_lines& parameters [[buffer(0)]],
                                  constant rasm_metal_grid_origin& origin [[buffer(1)]],
                                  const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const int2 size = int2(parameters.block.width, parameters.block.height);
    const int2 center = (size - 1) / 2;
    const float scale = parameters.matching.read(uint2(position.x, 0)).w;
    const auto axis = axes(spectrum);
    const auto diffract = diffracted(spectrum);
    const auto swept = [&](const thread auto& self, const int2 at, const float3 down, const float sum) -> float {
        const bool wrapping = at.x == size.x - 1;
        const int2 next = metal::select(at + int2(1, 0), int2(0, at.y + int(output.get_height())), bool2(wrapping));
        return metal::all(at < size) ? self(self, next, wrapping ? axis(scale, next.y - center.y) : down, sum + diffract(axis(scale, at.x - center.x), down)) : sum;
    };
    output.write(float4(swept(swept, int2(0, int(position.y)), axis(scale, int(position.y) - center.y), 0.0F)), position);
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
    const auto axis = axes(spectrum);
    const auto diffract = diffracted(spectrum);
    const auto line = [&](const uint row) -> float3 {
        const float normalization = sums.read(uint2(row, 0)).r;
        const float4 matching = parameters.matching.read(uint2(row, 0));
        return normalization > 0.0F ? matching.rgb * (diffract(axis(matching.w, offset.x), axis(matching.w, offset.y)) / normalization) : float3(0.0F);
    };
    const auto light = [&](const thread auto& self, const uint row, const float3 sum) -> float3 { return row < rows ? self(self, row + 1U, sum + line(row)) : sum; };
    output.write(float4(light(light, 0U, float3(0.0F)), float(metal::all(offset == 0))), position);
}

[[kernel]] void spectral_gain(Write output [[texture(0)]], constant Spectral_gain& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const int2 size = int2(parameters.width, int(output.get_height()));
    const int2 at = int2(position);
    const float2 frequency = float2(metal::select(at, at - size, at > size / 2)) / float2(size);
    const float ratio = metal::length_squared(float3(frequency, parameters.knee)) / metal::length_squared(float2(1.0F / float(metal::max(size.x, size.y)), parameters.knee));
    output.write(float4(metal::select(metal::pow(ratio, -parameters.exponent / 4.0F), 0.0F, metal::all(at == 0)), parameters.coverage, 0.0F, 0.0F), position);
}
