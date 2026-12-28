#include "convolution.h"
#include "deconvolution.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint filter_side [[function_constant(convolution_constant_side)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto clipped(const float4 light, const float clipping) -> bool3 { return light.rgb >= clipping * light.a; }

inline auto tapered(const float2 offset, const float reach) -> float {
    const float2 fall = metal::cos(M_PI_2_F * offset / (reach + 1.0F));
    return fall.x * fall.x * fall.y * fall.y;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [FILTER]

[[kernel]] void imaging_deconvolution_gain(device float4* const waves [[buffer(0)]], constant imaging_restoring_filter& record [[buffer(1)]]) {
    const uint2 position = grid_position();
    const uint2 sample(position.y % filter_side, position.x);
    const ulong at = ulong(position.y) * filter_side + position.x;
    const float4 total = waves[2U * filter_side * filter_side];
    const float4 passed = safe_div(waves[at], position.y < filter_side ? total.xxyy : total.zzww);
    const float2 cycles = convolution::Tiles{{}, filter_side}.frequency(sample);
    const float noise = record.noise * (1.0F + record.smoothness * metal::length_squared(cycles));
    const float2 power(metal::length_squared(passed.xy), metal::length_squared(passed.zw));
    waves[at] = passed * float4(1.0F, -1.0F, 1.0F, -1.0F) / (power + noise).xxyy;
}

[[kernel]] void imaging_deconvolution_taps(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const device float4* const waves [[buffer(0)]],
    constant imaging_restoring_filter& record [[buffer(1)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint2 size [[threads_per_threadgroup]],
    const uint2 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 scratch[2U * uint(convolution_line_samples)];
    threadgroup float2 warm[uint(convolution_line_samples)];
    const int side = int(filter_side);
    const int reach = int(output.get_width() / 2U);
    const int2 middle = int2(uint2(record.width, record.height) / 2U);
    const uint row = grid_group(group, size).y * size.y + local.y;
    const int beside = int(row) - reach;
    const uint line = uint((beside - middle.y + 2 * side) % side);
    const auto across = [&](const uint plane) {
        return convolution::Line::of(scratch, filter_side, local).transformed(-1.0F, [&](const uint column) { return waves[ulong(plane * filter_side + column) * filter_side + line]; });
    };
    across(0U).stored([&](const uint at, const float4 wave) { warm[local.y * filter_side + at] = wave.xz; });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    across(1U).stored([&](const uint at, const float4 wave) {
        const int along = (int(at) + middle.x + side / 2) % side - side / 2;
        const auto kept = [&] {
            const float share = tapered(float2(int2(along, beside)), float(reach));
            output.write(share * float4(warm[local.y * filter_side + at], wave.xz), uint2(uint(along + reach), row));
        };
        metal::abs(along) <= reach ? kept() : static_cast<void>(0);
    });
}

// --- [PICTURE]

[[kernel]] void imaging_deconvolution_bounded(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> restored [[texture(2)]],
    metal::texture2d<float, metal::access::read> least [[texture(3)]],
    metal::texture2d<float, metal::access::read> greatest [[texture(4)]],
    constant imaging_deconvolution& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 light = picture.read(position);
    const float3 low = least.read(position).rgb;
    const float3 high = greatest.read(position).rgb;
    const float3 room = record.overshoot * (high - low);
    const float3 most = metal::select(high + room, float3(INFINITY), clipped(light, record.clipping));
    output.write(float4(metal::clamp(restored.read(position).rgb, metal::max(low - room, 0.0F), most), light.a), position);
}

[[kernel]] void imaging_deconvolution_unclipped(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> spread [[texture(2)]],
    constant imaging_deconvolution& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 light = picture.read(position);
    output.write(float4(metal::select(light.rgb, metal::max(light.rgb, spread.read(position).rgb), clipped(light, record.clipping)), light.a), position);
}
