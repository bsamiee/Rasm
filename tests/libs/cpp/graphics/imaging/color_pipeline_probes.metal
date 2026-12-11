#include "graphics/imaging/color/composite.h"
#include "graphics/imaging/color/gamuts.h"
#include "graphics/imaging/color/transfers.h"
#include "graphics/shading/color.h"

using namespace metal;

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void pq_probe(const device float4* input [[buffer(0)]], device float2* output [[buffer(1)]], uint i [[thread_position_in_grid]]) {
    const float4 value = input[i];
    const Dynamic_range_parameters range{.white = value.z, .peak = value.w};
    const float3 encoded = pq_encoded(float3(value.x), range);
    const float3 decoded = pq_decoded(float3(value.y), range);
    output[i] = float2(encoded.x, decoded.x);
}

[[kernel]] void hlg_probe(const device float4* input [[buffer(0)]], device float2* output [[buffer(1)]], uint i [[thread_position_in_grid]]) {
    const float3 signal = hlg_oetf(float3(input[i].x));
    const float3 scene = hlg_inverse_oetf(float3(input[i].y));
    output[i] = float2(signal.x, scene.x);
}

template <bool Inverted>
[[kernel]] void hlg_system_probe(const device float4* input [[buffer(0)]], device float4* output [[buffer(1)]], uint i [[thread_position_in_grid]]) {
    const float4 value = input[i];
    const Transfer_hlg_parameters parameters{.transfer = {.inverted = uint(Inverted)}, .range = {.white = value.w, .peak = value.w}, .luminance = packed_float3(0.2627F, 0.6780F, 0.0593F)};
    output[i] = float4(transfer_hlg_applied(value.rgb, parameters), value.w);
}

template [[host_name("hlg_display")]] [[kernel]] void hlg_system_probe<true>(const device float4*, device float4*, uint);
template [[host_name("hlg_signal")]] [[kernel]] void hlg_system_probe<false>(const device float4*, device float4*, uint);

[[kernel]] void acescc_probe(const device float4* input [[buffer(0)]], device float2* output [[buffer(1)]], uint i [[thread_position_in_grid]]) {
    const float3 encoded = transfer_aces_cc_applied(float3(input[i].x), Transfer_parameters{.inverted = 0U});
    const float3 decoded = transfer_aces_cc_applied(float3(input[i].y), Transfer_parameters{.inverted = 1U});
    output[i] = float2(encoded.x, decoded.x);
}

[[kernel]] void camera_log_probe(const device float4* input [[buffer(0)]], device float2* output [[buffer(1)]], uint i [[thread_position_in_grid]]) {
    constexpr Log_curve_parameters curve{
        .log2_slope = packed_float3(0.5F),
        .log_side_offset = packed_float3(0.25F),
        .lin_side_slope = packed_float3(2.0F),
        .lin_side_offset = packed_float3(1.0F),
        .has_camera = 1U,
        .lin_side_break = packed_float3(0.5F),
        .linear_slope = packed_float3(0.75F),
    };
    const float3 encoded = log_curve_forward(curve, float3(input[i].x));
    const float3 decoded = log_curve_inverse(curve, float3(input[i].y));
    output[i] = float2(encoded.x, decoded.x);
}

template <bool MonCurve, bool Mirror, bool PassThrough>
[[kernel]] void exponent_probe(const device float4* input [[buffer(0)]], device float2* output [[buffer(1)]], uint i [[thread_position_in_grid]]) {
    const auto evaluated = [](const float3 x, const bool forward) {
        return exponent_applied(
            x, Exponent_parameters{.mon_curve = MonCurve, .mirror = Mirror, .pass_thru = PassThrough, .forward = forward, .power = packed_float3(2.0F), .offset = packed_float3(0.25F)});
    };
    const float3 encoded = evaluated(float3(input[i].x), true);
    const float3 decoded = evaluated(float3(input[i].y), false);
    output[i] = float2(encoded.x, decoded.x);
}

template [[host_name("exponent_basic")]] [[kernel]] void exponent_probe<false, false, false>(const device float4*, device float2*, uint);
template [[host_name("exponent_mirror")]] [[kernel]] void exponent_probe<false, true, false>(const device float4*, device float2*, uint);
template [[host_name("exponent_pass")]] [[kernel]] void exponent_probe<false, false, true>(const device float4*, device float2*, uint);
template [[host_name("exponent_mon")]] [[kernel]] void exponent_probe<true, false, false>(const device float4*, device float2*, uint);
template [[host_name("exponent_mon_mirror")]] [[kernel]] void exponent_probe<true, true, false>(const device float4*, device float2*, uint);

template <bool Inverted>
[[kernel]] void gamut_probe(const device float4* input [[buffer(0)]], device float4* output [[buffer(1)]], uint i [[thread_position_in_grid]]) {
    constexpr float3 threshold = float3(0.815F, 0.803F, 0.880F);
    constexpr float power = 1.2F;
    const Gamut_compression_parameters parameters{
        .threshold = packed_float3(threshold),
        .scale = packed_float3((1.0F - threshold) / powr(1.0F - powr((1.0F - threshold) / (float3(1.147F, 1.264F, 1.312F) - threshold), power), 1.0F / power)),
        .power = power,
        .inverted = uint(Inverted),
    };
    output[i] = float4(gamut_compression_applied(input[i].rgb, parameters), input[i].a);
}

template [[host_name("gamut_forward")]] [[kernel]] void gamut_probe<false>(const device float4*, device float4*, uint);
template [[host_name("gamut_inverse")]] [[kernel]] void gamut_probe<true>(const device float4*, device float4*, uint);

[[kernel]] void clip_probe(const device float4* input [[buffer(0)]], device float4* output [[buffer(1)]], uint i [[thread_position_in_grid]]) {
    const float4 value = input[i];
    output[i] = float4(clip_color(value.rgb, value.a), value.a);
}

[[kernel]] void associate_probe(const device float4* input [[buffer(0)]], device float4* output [[buffer(1)]], uint i [[thread_position_in_grid]]) {
    output[i] = premultiply(input[i], Alpha_association::stored);
}

[[kernel]] void unassociate_probe(const device float4* input [[buffer(0)]], device float4* output [[buffer(1)]], uint i [[thread_position_in_grid]]) {
    output[i] = unpremultiply(input[i], Alpha_association::stored);
}
