#include <metal_stdlib>

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"

#include "sky_segmentation.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float2 certain_ramp(0.80F, 0.98F);
constexpr constant metal::array<float2, 8> places_above{
    {float2(0.0F, -0.04F), float2(0.0F, -0.09F), float2(0.0F, -0.16F), float2(0.0F, -0.25F), float2(0.0F, -0.38F), float2(0.0F, -0.55F), float2(-0.06F, -0.12F), float2(0.06F, -0.12F)}
};

// --- [TYPES] ---------------------------------------------------------------------------

struct Sky_mode {
    float3 mean;
    float3 deviation;
    float2 noted;

    static auto of(const metal::texture2d<float, metal::access::read> profile, const int mode) -> Sky_mode {
        const auto [center, spread] = clamped_pair<2, 1>(profile, int2(2 * mode, 0));
        return {center.xyz, float3(center.w, spread.xy), spread.zw};
    }

    auto distance_squared(const float3 lab, const float vertical, const bool night) const -> float {
        constexpr float yellow = 0.004F;
        constexpr float pale = 0.002F;
        constexpr float lighter_reach = 1.85F;
        constexpr float horizon_light = 0.92F;
        constexpr float3 cloud_white(1.0F, 0.0F, -0.002F);
        const float target = night ? mean.x : mean.x + 0.14F * metal::max(horizon_light - mean.x, 0.0F) * vertical;
        const float3 start(target, mean.yz);
        const float3 offset = lab - start;
        const bool lighter = offset.x >= 0.0F;
        const bool yellowed = lab.z > yellow;
        const float darker = metal::max(deviation.x, 0.042F);
        const float2 scale = night ? float2(deviation.x * (lighter && !yellowed && lab.x <= 0.36F ? 2.6F : 1.0F),
                                         yellowed          ? 0.62F
                                         : offset.z < 0.0F ? 1.5F
                                                           : 1.35F)
                                   : float2(lighter                                       ? lighter_reach * deviation.x
                                            : lab.z <= metal::min(mean.z + pale, -0.001F) ? darker
                                                                                          : deviation.x,
                                         mean.z > yellow   ? 1.0F
                                         : offset.z < 0.0F ? 1.55F
                                         : lab.z > pale    ? 0.65F
                                                           : 1.15F);
        const float direct = metal::length_squared(safe_div(offset, float3(scale.x, deviation.y, scale.y * deviation.z)));
        const auto clouded = [&] {
            const float3 span = cloud_white - start;
            const float3 delta = metal::fma(-metal::saturate(safe_div(metal::dot(offset, span), metal::length_squared(span))), span, offset);
            const float3 wide = metal::max(float3(lighter_reach, 1.0F, 1.0F) * deviation, float3(0.065F, 0.018F, 0.022F));
            return metal::length_squared(safe_div(delta, float3(delta.x >= 0.0F ? wide.x : darker, wide.y, yellowed ? 0.65F * deviation.z : wide.z)));
        };
        const bool white = !yellowed || (lab.x >= horizon_light && lab.z <= 2.0F * yellow);
        return !night && mean.z < -0.018F && white && lab.x >= target - 0.04F ? metal::min(direct, clouded()) : direct;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto risen(const float2 ramp, const float level) -> float { return smootherstep(ramp.x, ramp.y, level); }

inline auto marked(const metal::texture2d<float> matte, const float2 share) -> float { return sampled_or(matte, share, float4(0.5F)).r; }

inline auto sky_color(const float4 texel) -> float3 {
    const float3 positive = metal::max(texel.rgb, 0.0F);
    const float peak = metal::max3(positive.r, positive.g, positive.b);
    const float alpha = association(texel.a);
    constexpr float room = 0.5F;
    const float eased = peak > alpha ? (1.0F + room - room * room * alpha / (peak - (1.0F - room) * alpha)) / peak : 1.0F / alpha;
    return present(eased * positive, texel.a > 0.0F && present(texel));
}

inline auto sky_lab(const float3 rgb) -> float3 { return present(rgb) ? rgb_to_oklab(rgb) : rgb; }

inline auto local_gradient(const metal::texture2d<float, metal::access::read> frame, const int2 position, const float3 center, const int step) -> float {
    const auto change = [&](const int2 axis) __attribute__((always_inline)) {
        const auto seen = [&](const int2 way) {
            const float3 lab = sky_lab(sky_color(clamped(frame, position + way)));
            return present(lab) ? lab : center;
        };
        const float3 rise = seen(axis) - seen(-axis);
        return metal::abs(rise.x) + 2.0F * metal::length(rise.yz);
    };
    return change(int2(step, 0)) + change(int2(0, step));
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel, required_threads_per_threadgroup(imaging_sky_profile_threads, 1, 1)]] void imaging_sky_profile(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    metal::texture2d<float> matte [[texture(2)]],
    constant imaging_sky& settings [[buffer(0)]],
    const uint index [[thread_index_in_threadgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]],
    const uint waves [[simdgroups_per_threadgroup]]) {
    constexpr uint threads = imaging_sky_profile_threads;
    constexpr uint profile_samples = 4U;
    constexpr uint profile_bins = 64U;
    constexpr float3 axes(1.0F, 2.0F, 2.0F);
    threadgroup metal::atomic_uint histogram[profile_bins];
    threadgroup ushort2 cumulative[profile_bins];
    threadgroup metal::float2x4 scratch[threads / least_lanes];
    threadgroup metal::float2x4 merged;
    const uint2 extent = texture_extent(frame);
    const int step = int(metal::max(extent.y / 400U, 1U));
    const Sample_sequence sites{0U, 0U, 0U, sequence_depth(threads * profile_samples)};
    const auto site = [&](const uint sample) { return sites(index * profile_samples + sample).square; };
    const bool matted = !metal::is_null_texture(matte);
    const auto measured_brightest = [&]() __attribute__((always_inline)) {
        cumulative_histogram(histogram, cumulative, {index, threads}, wave, [&](const auto vote) {
            return each(Steps<profile_samples>(), [&](const uint sample) {
                const float2 uv = site(sample);
                const float level = sky_lab(sky_color(frame.read(texel_under(uv, extent)))).x;
                return metal::isfinite(level) ? vote(uint(metal::saturate(level) * float(profile_bins - 1U) + 0.5F), as_type<uint>(ushort2(1, uv.y >= 0.55F))) : 0U;
            });
        });
        const auto percentile = [&](const uint plane, const float share) {
            const auto read = [&](const uint at) { return uint(cumulative[at][plane]); };
            return read(profile_bins - 1U) > 0U ? float(histogram_rank(profile_bins, share, read)) / float(profile_bins - 1U) : 0.0F;
        };
        return float2(percentile(0U, 0.95F), percentile(1U, 0.90F));
    };
    const float2 brightest = matted ? float2(0.0F) : measured_brightest();
    const auto classified = [&](const uint sample) {
        const float2 share = site(sample) * float2(1.0F, matted ? 1.0F : settings.band);
        const uint2 at = texel_under(share, extent);
        const float3 rgb = sky_color(frame.read(at));
        const float3 lab = sky_lab(rgb);
        const auto dark = [&](const float slope) {
            return (slope < 0.045F && metal::all(lab <= float3(0.30F, 0.025F, -0.002F))) || (slope < 0.035F && lab.x <= 0.14F && metal::abs(lab.y) <= 0.015F && lab.z <= 0.003F);
        };
        const auto stated = [&] { return !present(lab) || marked(matte, share) < certain_ramp.x ? 0.0F : dark(0.0F) ? -1.0F : 1.0F; };
        const auto seen = [&] {
            const bool foliage = rgb.g > 1.04F * metal::max(rgb.r, rgb.b) && lab.y < -0.022F;
            const float gradient = present(lab) && !foliage ? local_gradient(frame, int2(at), lab, step) : NAN;
            const bool clear = gradient < 0.085F && lab.x >= 0.28F && lab.z <= -0.014F;
            const bool overcast = gradient < 0.085F && lab.x >= 0.84F && metal::all(lab.yz <= float2(0.012F, 0.006F)) && metal::all(lab.x >= brightest + float2(-0.035F, 0.035F));
            const bool sunset = gradient < 0.055F && metal::all(lab >= float3(0.32F, -0.015F, -0.015F)) && metal::length(lab.yz) >= 0.045F;
            return clear || overcast || sunset ? 1.0F : -float(dark(gradient));
        };
        const float kind = matted ? stated() : seen();
        return kind != 0.0F ? float4(lab, kind) : float4(0.0F);
    };
    const auto samples = collected<profile_samples>(classified);
    const auto summed = [&](const auto term) __attribute__((always_inline)) {
        const metal::float2x4 own = unrolled<0, int(profile_samples)>(metal::float2x4(0.0F), [&](const int sample, const metal::float2x4 held) { return held + term(samples[uint(sample)]); });
        return group_sum(own, scratch, merged, {wave, waves});
    };
    const auto split = [](const float4 value, const bool first, const bool second) { return metal::float2x4(first ? value : float4(0.0F), second ? value : float4(0.0F)); };
    const metal::float2x4 kinds = summed([&](const float4 sample) { return split(float4(sample.xyz, 1.0F), sample.w > 0.0F, sample.w < 0.0F); });
    const bool night = kinds[1].w > kinds[0].w && kinds[1].w >= 40.0F;
    const float target_kind = night ? -1.0F : 1.0F;
    const float4 chosen = kinds[int(night)];
    const float total = metal::max(chosen.w, 1.0F);
    const float3 mean = chosen.xyz / total;
    const auto moments = [&](const metal::float2x3 focus, const bool squared) __attribute__((always_inline)) {
        return summed([&](const float4 sample) {
            const float3 from_first = sample.xyz - focus[0];
            const float3 from_second = sample.xyz - focus[1];
            const bool kept = sample.w == target_kind;
            const bool first = metal::length_squared(from_first * axes) <= metal::length_squared(from_second * axes);
            const float3 delta = first ? from_first : from_second;
            return split(float4(squared ? delta * delta : sample.xyz, 1.0F), kept && first, kept && !first);
        });
    };
    const auto spread = [](const float4 moment, const float3 most) { return metal::clamp(metal::sqrt(moment.xyz / metal::max(moment.w, 1.0F)), float3(0.024F, 0.012F, 0.014F), most); };
    const auto center = [&](const float4 moment) { return moment.w > 0.0F ? moment.xyz / moment.w : mean; };
    const auto centers_of = [&](const metal::float2x4 held) { return metal::float2x3(center(held[0]), center(held[1])); };
    const float3 deviation = spread(moments(metal::float2x3(mean, mean), true)[0], float3(0.14F, 0.055F, 0.065F));
    const auto fitted = [&] {
        const float3 offset = deviation * float3(0.5F, 0.0F, 0.6F);
        return fold(Steps<2U>(), moments(metal::float2x3(mean - offset, mean + offset), false), [&](const uint, const metal::float2x4 held) { return moments(centers_of(held), false); });
    };
    const metal::float2x4 fit = night || chosen.w == 0.0F ? metal::float2x4(0.0F) : fitted();
    const metal::float2x3 centers = centers_of(fit);
    const bool bimodal = metal::length((centers[1] - centers[0]) * axes) > 0.095F && metal::min(fit[0].w, fit[1].w) / total >= 0.10F;
    const metal::float2x4 variance = bimodal ? moments(centers, true) : metal::float2x4(0.0F);
    each_share<2U>(2U, {index, threads}, [&](const uint mode) {
        const float3 reach = bimodal ? spread(variance[int(mode)], float3(0.11F, 0.045F, 0.055F)) : deviation;
        const float2 noted =
            mode == 0U ? float2(matted ? float(chosen.w >= 16.0F) : risen(float2(0.05F, 0.20F), chosen.w / float(profile_samples * threads)), float(night)) : float2(float(bimodal), 0.0F);
        output.write(float4(bimodal ? centers[int(mode)] : mean, reach.x), uint2(2U * mode, 0U));
        output.write(float4(reach.yz, noted), uint2(2U * mode + 1U, 0U));
    });
}

[[kernel]] void imaging_sky_key(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    metal::texture2d<float, metal::access::read> profile [[texture(2)]],
    metal::texture2d<float> matte [[texture(3)]]) {
    const uint2 position = grid_position();
    const float3 rgb = sky_color(frame.read(position));
    const auto keyed = [&] {
        const float2 point = graphics::shading::sample_position(position);
        const float2 extent = float2(texture_extent(frame));
        const Sky_mode first = Sky_mode::of(profile, 0);
        const Sky_mode second = Sky_mode::of(profile, 1);
        const bool night = first.noted.y > 0.5F;
        const float3 lab = rgb_to_oklab(rgb);
        const float vertical = point.y / extent.y;
        const auto distance_to = [&](const Sky_mode mode) { return mode.distance_squared(lab, vertical, night); };
        const float nearest = second.noted.x > 0.5F ? metal::min(distance_to(first), distance_to(second)) : distance_to(first);
        const float foliage = risen(float2(1.03F, 1.16F), safe_div(rgb.g, metal::max(rgb.r, rgb.b))) * risen(float2(-0.010F, -0.032F), lab.y);
        const float marking = marked(matte, point / extent);
        const float certain = risen(certain_ramp, marking);
        const float likeness = first.noted.x * risen(float2(3.2F, 1.15F), metal::sqrt(nearest)) * (1.0F - foliage);
        return float4(metal::clamp(likeness, certain, risen(float2(0.02F, 0.25F), marking)), certain, float(!night && lab.x >= 0.40F && lab.z <= -0.032F), 1.0F);
    };
    output.write(present(rgb) ? keyed() : float4(0.0F, 0.0F, 0.0F, 1.0F), position);
}

[[kernel]] void imaging_sky_coarse(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> key [[texture(1)]]) {
    constexpr int stride = imaging_sky_coarse_stride;
    constexpr uint widest = uint(stride) + 2U;
    const uint2 position = grid_position();
    const int2 corner = int2(position) * stride;
    const Pixel_bounds region = Pixel_bounds::of({corner.x - 1, corner.y - 1, corner.x + stride + 1, corner.y + stride + 1}, texture_extent(key));
    const uint2 span = region.size();
    const uint area = span.x * span.y;
    const float3 sums = fold(Steps<widest * widest>(area), float3(0.0F), [&](const uint tap, const float3 held) {
        const float2 own = key.read(region.first + uint2(tap % span.x, tap / span.x)).rg;
        return held + float3(own.r > 0.45F ? float2(own.r, 1.0F) : float2(0.0F), own.g);
    });
    output.write(float4(risen(float2(0.28F, 0.62F), safe_div(sums.y, float(area))) * safe_div(sums.x, sums.y), safe_div(sums.z, float(area)), 0.0F, 1.0F), position);
}

[[kernel]] void imaging_sky_sweep(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> mask [[texture(1)]],
    metal::texture2d<float, metal::access::read> reached [[texture(2)]],
    constant float& retention [[buffer(0)]],
    constant int2& direction [[buffer(1)]]) {
    const int2 extent = int2(texture_extent(output));
    const int2 first = int2(grid_position()) + metal::select(int2(0), extent - 1, direction < 0);
    const uint length = uint(direction.x == 0 ? extent.y : extent.x);
    const float adjacent = metal::powr(retention, 1.0F / float(metal::max(length - 1U, 1U)));
    static_cast<void>(fold(Steps<shading_grid_longest_side>(length), 0.0F, [&](const uint step, const float carry) {
        const uint2 cell = uint2(first + direction * int(step));
        const auto [open, seeded] = mask.read(cell).rg;
        const float next = cell.y == 0U ? open : metal::min(metal::max(read_or(reached, cell, float4(seeded)).r, carry * adjacent), open);
        output.write(float4(float3(next), 1.0F), cell);
        return next;
    }));
}

[[kernel]] void imaging_sky_matte(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> key [[texture(1)]], metal::texture2d<float> reached [[texture(2)]]) {
    const uint2 position = grid_position();
    const float4 own = key.read(position);
    const auto covered = [&] {
        constexpr float3 taps(-2.0F, 0.0F, 1.0F);
        const float2 base = float2(position / uint(imaging_sky_coarse_stride)) + 1.0F;
        const float2 cells = float2(texture_extent(reached));
        const float4 quads =
            unrolled<0, 9>(float4(0.0F), [&](const int tap, const float4 held) { return metal::max(held, reached.gather(unit_linear, (base + float2(taps[tap % 3], taps[tap / 3])) / cells)); });
        const float near = metal::max(metal::max3(quads.x, quads.y, quads.z), quads.w);
        const auto pocket = [&] {
            const float2 at = graphics::shading::sample_position(position) / float(imaging_sky_coarse_stride);
            const float2 extent = float2(texture_extent(key)) / float(imaging_sky_coarse_stride);
            const float above =
                fold(Steps<uint(places_above.size())>(), near, [&](const uint tap, const float held) { return metal::max(held, reached.sample(edge_linear, at + places_above[tap] * extent).r); });
            return own.b * risen(float2(0.72F, 0.90F), own.r) * risen(float2(0.45F, 0.80F), above);
        };
        const float support = own.b > 0.0F && own.r > 0.72F && near < 0.52F ? metal::max(near, pocket()) : near;
        return own.r * risen(float2(0.18F, 0.52F), support);
    };
    output.write(float4(float3(own.r > 0.0F ? covered() : 0.0F), 1.0F), position);
}
