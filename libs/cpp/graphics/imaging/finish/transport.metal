#include <metal_stdlib>

#include "graphics/imaging/finish/matching.h"
#include "graphics/imaging/finish/transport.h"
#include "graphics/imaging/grid.h"
#include "graphics/shading/color.h"
#include "graphics/shading/perceptual.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint transport_bin_limit = 1U << 10U;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void transport_identity(metal::texture3d<float, metal::access::write> output [[texture(0)]], const uint3 id [[thread_position_in_grid]]) {
    output.write(float4(float3(id) / float(output.get_width() - 1U), 1.0F), id);
}

[[kernel]] void transport_sample(metal::texture2d<float> source [[texture(0)]],
    metal::texture2d<float> reference [[texture(1)]],
    metal::texture3d<float> table [[texture(2)]],
    device metal::atomic_uint* const histogram [[buffer(0)]],
    constant Transport_parameters& record [[buffer(1)]],
    const uint2 id [[thread_position_in_grid]],
    const uint2 samples [[threads_per_grid]]) {
    const float3 axis = transport::axis(record.round, record.seed);
    const float2 uv = transport::sample_point(id, samples, record.seed);
    const auto deposit = [&](const float4 sample, const uint start) {
        const uint bin = transport::bin_of(sample.rgb, axis, record.bins);
        static_cast<void>(metal::atomic_fetch_add_explicit(histogram + start + bin, transport::weight(sample.a), metal::memory_order_relaxed));
    };
    deposit(transport::sampled(uv, source, [&](const float3 rgb) { return transport::looked_up(table, rgb); }), 0U);
    deposit(transport::sampled(uv, reference, [](const float3 rgb) { return rgb; }), record.bins);
}

[[kernel]] void transport_accumulate(device uint* const histograms [[buffer(0)]], constant Transport_parameters& record [[buffer(1)]], const uint id [[thread_position_in_grid]]) {
    device uint* const cumulative = histograms + id * record.bins;
    static_cast<void>(fold(0U, metal::min(record.bins, transport_bin_limit), 1U, 0U, [&](const uint bin, const uint before) { return cumulative[bin] = before + cumulative[bin]; }));
}

[[kernel]] void transport_curve(metal::texture2d<float, metal::access::write> output [[texture(0)]], const device uint* const standard [[buffer(0)]], const uint id [[thread_position_in_grid]]) {
    const uint bins = output.get_width();
    const auto cumulative = [&](const uint bin) { return float2(standard[bin], standard[bins + bin]); };
    output.write(float4(transport::correction(id, bins, cumulative)), uint2(id, 0U));
}

[[kernel]] void transport_remap(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    metal::texture3d<float, metal::access::read> current [[texture(1)]],
    metal::texture2d<float> curve [[texture(2)]],
    constant Transport_parameters& record [[buffer(0)]],
    const uint3 id [[thread_position_in_grid]]) {
    output.write(float4(transport::remapped(current.read(id).rgb, transport::axis(record.round, record.seed), curve, record.adaptation), 1.0F), id);
}

[[kernel]] void transport_smooth(
    metal::texture3d<float, metal::access::write> output [[texture(0)]], metal::texture3d<float, metal::access::read> current [[texture(1)]], const uint3 id [[thread_position_in_grid]]) {
    const float3 color = transport::smoothed(id, int(output.get_width()) - 1, [&](const uint3 node) { return current.read(node).rgb; });
    output.write(float4(color, 1.0F), id);
}

[[kernel]] void transport_apply(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture3d<float> table [[texture(2)]],
    metal::texture2d<float, metal::access::read> protection [[texture(3)]],
    constant Match_apply& settings [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 at = grid_position(origin);
    const float4 texel = source.read(at);
    const float4 straight = unpremultiply(texel);
    const float2 strength = match_strength(settings) * (metal::is_null_texture(protection) ? 1.0F : 1.0F - metal::saturate(protection.read(at).r));
    const auto matched = [&] {
        const float3 domain = metal::saturate(straight.rgb);
        const float3 lab = rgb_to_oklab(domain);
        const float3 target = rgb_to_oklab(metal::saturate(transport::looked_up(table, domain)));
        const float kept = match_freedom(settings, metal::saturate(lab.x), polar_lab(lab, match_skin_hue)).x;
        const float3 result = metal::mix(lab, target, float3(strength.x, float2(strength.y * kept)));
        return premultiply(float4(straight.rgb + oklab_to_rgb(result) - domain, texel.a));
    };
    output.write(texel.a > 0.0F && metal::any(strength > 0.0F) ? matched() : texel, at);
}
