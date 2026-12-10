#include <metal_stdlib>

#include "metal/shaders/compute/optics/filtering.h"
#include "metal/shaders/shared/iris.h"
#include "metal/shaders/shared/shader_types.h"

// --- [TYPES] ---------------------------------------------------------------------------

using Read = metal::texture2d<float, metal::access::read>;
using Write = metal::texture2d<float, metal::access::write>;

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto sinc(const float x) -> float { return x == 0.0F ? 1.0F : metal::sinpi(x) / (M_PI_F * x); }

inline auto energy(const Read spectrum, const int grid, const float2 point) -> float {
    const float2 base = metal::floor(point);
    const float2 share = point - base;
    const int2 remainder = int2(metal::fmod(base, float2(grid)));
    const int2 first = metal::select(remainder, remainder + grid, remainder < 0);
    const int2 last = metal::select(first + 1, int2(0), first == grid - 1);
    float4 taps;
    for (int tap = 0; tap < 4; ++tap) {
        const int2 at = metal::select(first, last, bool2((tap & 1) != 0, tap >= 2));
        const int2 reflected = metal::select(at, grid - at, at != 0);
        taps[tap] = spectrum.read(uint2(at.x <= grid / 2 ? at : reflected)).r;
    }
    const float2 rows = metal::mix(taps.xz, taps.yw, share.x);
    return metal::mix(rows.x, rows.y, share.y);
}

inline auto diffracted(const Read spectrum, const int grid, const float scale, const float2 offset) -> float {
    if (metal::all(offset == 0.0F)) {
        return spectrum.read(uint2(uint(grid / 2))).r;
    }
    const float2 point = float(grid / 2) + scale * offset;
    if (!metal::all(metal::isfinite(point))) {
        return 0.0F;
    }
    const float2 window = (scale / float(grid)) * offset;
    const float amplitude = sinc(window.x) * sinc(window.y);
    return energy(spectrum, grid, point) * (amplitude * amplitude);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void diffraction_iris(Write output [[texture(0)]], constant Diffraction_iris_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 corner = float2(int2(position) - parameters.side / 2);
    const float sign = (position.x + position.y) % 2 == 0 ? 1.0F : -1.0F;
    output.write(float4(sign * iris_mass(parameters.iris, float(parameters.side) / (2.0F * parameters.iris.circumradius), 0.0F, float4(corner, corner + 1.0F), parameters.rule)), position);
}

[[kernel]] void diffraction_lines(Write output [[texture(0)]],
                                  Read spectrum [[texture(1)]],
                                  constant Diffraction_lines& parameters [[buffer(0)]],
                                  constant rasm_metal_grid_origin& origin [[buffer(1)]],
                                  const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const int grid = int(spectrum.get_height());
    const int2 center = (int2(parameters.block.width, parameters.block.height) - 1) / 2;
    const float scale = parameters.scale / parameters.matching.read(uint2(position.x, 0)).w;
    float sum = 0.0F;
    for (int down = int(position.y); down < parameters.block.height; down += int(output.get_height())) {
        for (int across = 0; across < parameters.block.width; ++across) {
            sum += diffracted(spectrum, grid, scale, float2(int2(across, down) - center));
        }
    }
    output.write(float4(sum), position);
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
    if (metal::any(at >= size)) {
        output.write(float4(0.0F), position);
        return;
    }
    const int grid = int(spectrum.get_height());
    const int2 center = (size - 1) / 2;
    const float2 offset = float2(at - center);
    float3 sum = float3(0.0F);
    for (uint row = 0; row < parameters.matching.get_width(); ++row) {
        const float normalization = sums.read(uint2(row, 0)).r;
        if (normalization > 0.0F) {
            const float4 matching = parameters.matching.read(uint2(row, 0));
            sum += matching.rgb * diffracted(spectrum, grid, parameters.scale / matching.w, offset) / normalization;
        }
    }
    output.write(float4(sum, metal::all(at == center) ? 1.0F : 0.0F), position);
}

[[kernel]] void spectral_gain(Write output [[texture(0)]], constant Spectral_gain& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 frequency =
        float2(float(position.x), position.y <= uint(parameters.height / 2) ? float(position.y) : float(int(position.y) - parameters.height)) / float2(parameters.width, parameters.height);
    const float knee = 1.0F / parameters.scale;
    const float reference = metal::pow(1.0F / float(metal::max(parameters.width, parameters.height)), 2.0F) + knee * knee;
    const float gain = metal::all(position == uint2(0)) ? 0.0F : metal::pow((metal::dot(frequency, frequency) + knee * knee) / reference, -parameters.exponent / 4.0F);
    output.write(float4(gain, parameters.coverage, 0.0F, 0.0F), position);
}
