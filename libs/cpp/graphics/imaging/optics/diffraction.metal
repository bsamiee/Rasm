#include <metal_stdlib>

#include "graphics/imaging/grid.h"
#include "graphics/imaging/optics/diffraction.h"
#include "graphics/shading/aperture.h"
#include "graphics/shading/sampling.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

struct Frequency {
    int bin;
    float fraction;
    float power;
};

inline auto frequency(const int grid, const float scale, const int offset) -> Frequency {
#pragma METAL fp math_mode(safe)
    const float reach = offset == 0 ? 0.0F : scale * float(offset);
    const float turns = reach / float(grid);
    const float lobe = turns == 0.0F ? 1.0F : metal::sinpi(turns - metal::rint(turns)) / (M_PI_F * turns);
    const float coordinate = float(grid / 2) + coordinate_remainder(reach, float(grid));
    const int base = int(metal::floor(coordinate));
    return {wrapped_index(metal_wrap_mode_code_periodic, base, grid), coordinate - float(base), lobe * lobe};
}

inline auto diffracted(const metal::texture2d<float, metal::access::read> spectrum, const Frequency across, const Frequency down) -> float {
    const int grid = int(spectrum.get_height());
    const auto energy = [&] {
        const int2 first(across.bin, down.bin);
        const int2 last = metal::select(first + 1, int2(0), first == grid - 1);
        const auto column = [&](const int x) {
            const int3 at(x, first.y, last.y);
            const int3 stored = metal::select(at, grid - at, at != 0 && x > grid / 2);
            const float upper = spectrum.read(uint2(stored.xy)).r;
            return down.fraction == 0.0F ? upper : metal::mix(upper, spectrum.read(uint2(stored.xz)).r, down.fraction);
        };
        const float left = column(first.x);
        return across.fraction == 0.0F ? left : metal::mix(left, column(last.x), across.fraction);
    };
    const float power = across.power * down.power;
    return power > 0.0F ? power * energy() : 0.0F;
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void diffraction_iris(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Diffraction_iris_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const int side = int(output.get_width());
    const float2 corner = float2(int2(position) - side / 2);
    const float sign = 1.0F - 2.0F * float((position.x + position.y) % 2U);
    output.write(float4(sign * iris_mass(parameters.iris, float(side) / (2.0F * parameters.iris.circumradius), 0.0F, float4(corner, corner + 1.0F), parameters.rule)), position);
}

[[kernel]] void diffraction_lines(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> spectrum [[texture(1)]],
    constant Diffraction_lines& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const int2 size = spread_extent(parameters.block);
    const int2 center = spread_center(size);
    const float scale = parameters.matching.read(uint2(position.x, 0)).w;
    const int grid = int(spectrum.get_height());
    const float total = fold(position.y, uint(size.y), output.get_height(), 0.0F, [&](const uint row, const float sum) {
        const Frequency down = frequency(grid, scale, int(row) - center.y);
        return fold(0U, uint(size.x), 1U, sum, [&](const uint column, const float held) { return held + diffracted(spectrum, frequency(grid, scale, int(column) - center.x), down); });
    });
    output.write(float4(total), position);
}

[[kernel]] void diffraction(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> spectrum [[texture(1)]],
    metal::texture2d<float, metal::access::read> sums [[texture(2)]],
    constant Diffraction_lines& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const int2 at = spread_position(parameters.block, position);
    const int2 size = spread_extent(parameters.block);
    const int2 offset = at - spread_center(size);
    const uint rows = metal::select(0U, parameters.matching.get_width(), metal::all(at >= 0 && at < size));
    const int grid = int(spectrum.get_height());
    const auto line = [&](const uint row) -> float3 {
        const float normalization = sums.read(uint2(row, 0)).r;
        const float4 matching = parameters.matching.read(uint2(row, 0));
        return normalization > 0.0F
                   ? matching.rgb * (diffracted(spectrum, frequency(grid, matching.w, offset.x), frequency(grid, matching.w, offset.y)) / normalization)
                   : float3(0.0F);
    };
    const float3 light = fold(0U, rows, 1U, float3(0.0F), [&](const uint row, const float3 sum) { return sum + line(row); });
    output.write(float4(light, float(rows != 0U && metal::all(offset == 0))), position);
}

[[kernel]] void spectral_gain(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Spectral_gain& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const int2 at = int2(position);
    const auto response = [&] {
        const int2 size(parameters.width, int(output.get_height()));
        const float2 coordinate = float2(metal::min(at, size - at)) / float2(size);
        const float fundamental = 1.0F / float(metal::max(size.x, size.y));
        const float ratio = metal::length_squared(float3(coordinate, parameters.knee)) / metal::length_squared(float2(fundamental, parameters.knee));
        return metal::fast::powr(ratio, -parameters.exponent / 4.0F);
    };
    output.write(float4(metal::all(at == 0) ? 0.0F : response(), parameters.coverage, 0.0F, 0.0F), position);
}

[[kernel]] void spread_resolve(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> full_input [[texture(1)]],
    metal::texture2d<float, metal::access::sample> coarse_input [[texture(2)]],
    metal::texture2d<float, metal::access::sample> coarse_convolved [[texture(3)]],
    metal::texture2d<float, metal::access::read> spread [[texture(4)]],
    metal::texture2d<float, metal::access::read> mean [[texture(5)]]) {
    const uint2 position = grid_position();
    const uint2 spread_size(spread.get_width(), spread.get_height());
    const float4 center = spread.read(uint2(spread_center(int2(spread_size))));
    const float area = float(spread_size.x) * float(spread_size.y);
    const float4 total = mean.read(uint2(0U, 0U)) * area;
    const float4 impulse = metal::clamp(safe_div(center, total), float4(0.0F), float4(1.0F));
    const float2 uv = (float2(position) + 0.5F) / float2(output.get_width(), output.get_height());
    const float4 blurred = cubic_bspline(coarse_convolved, uv);
    const auto restored = [&] { return metal::fma(impulse, full_input.read(position) - cubic_bspline(coarse_input, uv), blurred); };
    output.write(metal::any(impulse > 0.0F) ? restored() : blurred, position);
}
