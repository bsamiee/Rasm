#include "graphics/imaging/color/gamuts.h"
#include "graphics/imaging/color/transfers.h"
#include "graphics/shading/color.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto pq_transfer(const float3 color, const float white, const uint inverted) -> float3 {
    return transfer_pq_applied(color, Transfer_pq_parameters{.transfer = {.inverted = inverted}, .range = {.white = white, .peak = st2084_peak}});
}

inline auto hlg_transfer(const float3 color, const float peak, const uint inverted) -> float3 {
    return transfer_hlg_applied(
        color, Transfer_hlg_parameters{.transfer = {.inverted = inverted}, .range = {.white = peak, .peak = peak}, .luminance = packed_float3(0.2627F, 0.6780F, 0.0593F)});
}

inline auto aces_cc_transfer(const float3 color, const float, const uint inverted) -> float3 { return transfer_aces_cc_applied(color, Transfer_parameters{.inverted = inverted}); }

inline auto camera_log_transfer(const float3 color, const float, const uint inverted) -> float3 {
    constexpr Log_curve_parameters curve{
        .log2_slope = packed_float3(0.5F),
        .log_side_offset = packed_float3(0.25F),
        .lin_side_slope = packed_float3(2.0F),
        .lin_side_offset = packed_float3(1.0F),
        .has_camera = 1U,
        .lin_side_break = packed_float3(0.5F),
        .linear_slope = packed_float3(0.75F),
    };
    return log_applied(color, Log_parameters{.curve = curve, .inverted = inverted});
}

inline auto exponent_transfer(const float3 color, const float form, const uint inverted) -> float3 {
    const uint3 flags = (uint3(uint(form)) >> uint3(0U, 1U, 2U)) & 1U;
    return exponent_applied(color,
        Exponent_parameters{
            .mon_curve = flags.x, .mirror = flags.y, .pass_thru = flags.z, .forward = inverted ^ 1U, .power = packed_float3(2.0F), .offset = packed_float3(0.25F)});
}

inline auto gamut_transfer(const float3 color, const float, const uint inverted) -> float3 {
    constexpr float3 threshold = float3(0.815F, 0.803F, 0.880F);
    constexpr float power = 1.2F;
    const Gamut_compression_parameters parameters{
        .threshold = packed_float3(threshold),
        .scale = packed_float3((1.0F - threshold) / metal::powr(1.0F - metal::powr((1.0F - threshold) / (float3(1.147F, 1.264F, 1.312F) - threshold), power), 1.0F / power)),
        .power = power,
        .inverted = inverted,
    };
    return gamut_compression_applied(color, parameters);
}

inline auto association_transfer(const float3 color, const float alpha, const uint inverted) -> float3 {
    const float4 stored = float4(color, alpha);
    return (inverted != 0U ? unpremultiply_translucent(stored) : premultiply_translucent(stored)).rgb;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

template <auto& Applied>
[[kernel]] void transfer_probe(const device float4* input [[buffer(0)]], device float4* output [[buffer(1)]], const uint i [[thread_position_in_grid]]) {
    const float4 value = input[i];
    output[i] = float4(Applied(value.rgb, value.a, i & 1U), value.a);
}

template [[host_name("pq")]] [[kernel]] decltype(transfer_probe<pq_transfer>) transfer_probe<pq_transfer>;
template [[host_name("hlg")]] [[kernel]] decltype(transfer_probe<hlg_transfer>) transfer_probe<hlg_transfer>;
template [[host_name("aces_cc")]] [[kernel]] decltype(transfer_probe<aces_cc_transfer>) transfer_probe<aces_cc_transfer>;
template [[host_name("camera_log")]] [[kernel]] decltype(transfer_probe<camera_log_transfer>) transfer_probe<camera_log_transfer>;
template [[host_name("exponent")]] [[kernel]] decltype(transfer_probe<exponent_transfer>) transfer_probe<exponent_transfer>;
template [[host_name("gamut")]] [[kernel]] decltype(transfer_probe<gamut_transfer>) transfer_probe<gamut_transfer>;
template [[host_name("association")]] [[kernel]] decltype(transfer_probe<association_transfer>) transfer_probe<association_transfer>;
