#include "graphics/shading/color/perceptual.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#include "matching.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler picture_uv(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void color_match_curve(metal::texture2d<float, metal::access::write> curve [[texture(0)]],
    metal::texture2d<float, metal::access::sample> source [[texture(1)]],
    metal::texture2d<float, metal::access::sample> reference [[texture(2)]],
    metal::texture2d<float, metal::access::sample> lattice [[texture(3)]],
    constant Color_match_round& parameters [[buffer(0)]],
    const uint index [[thread_index_in_threadgroup]],
    const uint stride [[threads_per_threadgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]]) {
    constexpr uint side = 96U;
    threadgroup metal::atomic_uint counts[match_bins];
    threadgroup uint before[match_bins];
    threadgroup uint after[match_bins];
    const Worker worker{index, stride};
    const Color_match_round settings = parameters;
    const float3 along = color_matching::direction(settings);
    const color_matching::Displacement_lattice displacement(lattice);
    const auto counted = [&](threadgroup uint(&cumulative)[match_bins], const metal::texture2d<float, metal::access::sample> picture, const bool displaced) {
        cumulative_histogram(counts, cumulative, worker, wave, [&](const auto vote) {
            return each_share<side * side>(side * side, worker, [&](const uint tap) {
                const uint2 cell(tap % side, tap / side);
                const float3 draws = sample_sequence(cell, 0U, settings.seed).triple(0U);
                const float4 color = unpremultiply(picture.sample(picture_uv, (float2(cell) + draws.xy) / float(side)));
                const float3 lab = rgb_to_oklab(color.rgb) + (displaced ? displacement(color.rgb) : float3(0.0F));
                const float place = metal::saturate(0.5F + 0.5F * metal::dot(lab, along) / settings.span);
                const bool usable = color.a > draws.z && metal::max3(color.r, color.g, color.b) < settings.clipping;
                return vote(metal::min(uint(place * float(match_bins)), match_bins - 1U), uint(usable));
            });
        });
    };
    counted(before, source, settings.round > 0U);
    counted(after, reference, false);
    each_share<match_bins>(match_bins, worker, [&](const uint bin) {
        const float change = color_matching::correction(bin, match_bins, [&](const uint at) { return float2(before[at], after[at]); });
        curve.write(float4(2.0F * settings.span * settings.adaptation * change), uint2(bin, 0U));
    });
}

[[kernel]] void color_match_displaced(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> lattice [[texture(1)]],
    metal::texture2d<float, metal::access::sample> curve [[texture(2)]],
    constant Color_match_round& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Color_match_round settings = parameters;
    const uint side = output.get_height();
    const float3 root = float3(color_matching::Displacement_lattice::node(position, side)) / float(side - 1U);
    const float3 held = settings.round > 0U ? lattice.read(position).rgb : float3(0.0F);
    const float3 along = color_matching::direction(settings);
    const float place = 0.5F + 0.5F * metal::dot(rgb_to_oklab(root * root * root) + held, along) / settings.span;
    output.write(float4(held + curve.sample(picture_uv, float2(place, 0.5F)).r * along, 1.0F), position);
}

[[kernel]] void color_match_smoothed(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::sample> lattice [[texture(1)]]) {
    const uint2 position = grid_position();
    const color_matching::Displacement_lattice displacement(lattice);
    const int last = int(displacement.side) - 1;
    const int3 node = int3(color_matching::Displacement_lattice::node(position, displacement.side));
    const auto pair = [&](const int3 step) { return displacement.at(metal::min(node + step, last)) + displacement.at(metal::max(node - step, 0)); };
    output.write(float4(0.5F * displacement.at(node) + (pair(int3(1, 0, 0)) + pair(int3(0, 1, 0)) + pair(int3(0, 0, 1))) / 12.0F, 1.0F), position);
}

[[kernel]] void color_match_applied(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::sample> lattice [[texture(2)]],
    metal::texture2d<float, metal::access::sample> protection [[texture(3)]],
    constant Color_match& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 color = source.read(position);
    const auto applied = [&] {
        const float2 uv = shading::sample_position(position) / float2(texture_extent(source));
        const float kept = metal::is_null_texture(protection) ? 0.0F : metal::saturate(protection.sample(picture_uv, uv).r);
        return map_unpremultiplied(color, [&](const float3 rgb) {
            const float3 change = (1.0F - kept) * color_matching::Displacement_lattice(lattice)(rgb);
            return color_matching::matched(rgb, change, parameters);
        });
    };
    output.write(color.a > 0.0F && parameters.strength > 0.0F ? applied() : color, position);
}
