#include <metal_stdlib>

#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#include "sky_segmentation.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Ring {
    int radius;
    float weight;
};

struct Pixel_region {
    int2 first;
    int2 end;
};

struct Blue_reach {
    float yellowed;
    float bluer;
    float paler;
    float neutral;
};

struct Appearance {
    float3 low;
    float3 high;
    float gradient;
};

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint profile_samples = 4U;
constexpr constant uint profile_bins = 64U;
constexpr constant uint profile_fits = 2U;
constexpr constant uint sky_modes = 2U;

constexpr constant uint profile_lines = 400U;
constexpr constant float ground_start = 0.55F;
constexpr constant float bright_share = 0.95F;
constexpr constant float bright_ground_share = 0.90F;
constexpr constant float highlight_ceiling = 1.5F;

constexpr constant Appearance clear_day{float3(0.28F, -INFINITY, -INFINITY), float3(INFINITY, INFINITY, -0.014F), 0.085F};
constexpr constant Appearance overcast_day{float3(0.84F, -INFINITY, -INFINITY), float3(INFINITY, 0.012F, 0.006F), 0.085F};
constexpr constant Appearance warm_sunset{float3(0.32F, -0.015F, -0.015F), float3(INFINITY), 0.055F};
constexpr constant Appearance blue_night{float3(-INFINITY), float3(0.30F, 0.025F, -0.002F), 0.045F};
constexpr constant Appearance black_night{float3(-INFINITY, -0.015F, -INFINITY), float3(0.14F, 0.015F, 0.003F), 0.035F};
constexpr constant Appearance blue_pocket{float3(0.40F, -INFINITY, -INFINITY), float3(INFINITY, INFINITY, -0.032F), INFINITY};
constexpr constant float sunset_chroma = 0.045F;
constexpr constant float overcast_margin = 0.035F;
constexpr constant float foliage_excess = 1.04F;
constexpr constant float foliage_green = -0.022F;
constexpr constant float night_samples = 40.0F;

constexpr constant float3 mode_axes(1.0F, 2.0F, 2.0F);
constexpr constant float3 mode_offset(0.5F, 0.0F, 0.6F);
constexpr constant float mode_separation = 0.095F;
constexpr constant float mode_share = 0.10F;
constexpr constant float3 least_deviation(0.024F, 0.012F, 0.014F);
constexpr constant float3 whole_deviation(0.14F, 0.055F, 0.065F);
constexpr constant float3 mode_deviation(0.11F, 0.045F, 0.055F);

constexpr constant Blue_reach blue_by_day{.yellowed = 1.0F, .bluer = 1.55F, .paler = 0.65F, .neutral = 1.15F};
constexpr constant Blue_reach blue_by_night{.yellowed = 0.62F, .bluer = 1.5F, .paler = 1.35F, .neutral = 1.35F};
constexpr constant float yellow = 0.004F;
constexpr constant float pale = 0.002F;
constexpr constant float faint_blue = -0.001F;
constexpr constant float lighter_reach = 1.85F;
constexpr constant float darker_deviation = 0.042F;
constexpr constant float horizon_light = 0.92F;
constexpr constant float horizon_rise = 0.14F;
constexpr constant float night_glow = 0.36F;
constexpr constant float night_glow_reach = 2.6F;
constexpr constant float3 cloud_white(1.0F, 0.0F, -0.002F);
constexpr constant float3 cloud_deviation(0.065F, 0.018F, 0.022F);
constexpr constant float cloud_yellow = 0.65F;
constexpr constant float cloudy_blue = -0.018F;
constexpr constant float cloud_shadow = 0.04F;

constexpr constant float2 presence_ramp(0.05F, 0.20F);
constexpr constant float2 likeness_ramp(3.2F, 1.15F);
constexpr constant float2 leaf_excess_ramp(1.03F, 1.16F);
constexpr constant float2 leaf_green_ramp(-0.010F, -0.032F);
constexpr constant float2 coarse_ramp(0.28F, 0.62F);
constexpr constant float2 above_ramp(0.45F, 0.80F);
constexpr constant float2 pocket_ramp(0.72F, 0.90F);
constexpr constant float2 candidate_ramp(0.75F, 0.94F);
constexpr constant float2 reached_ramp(0.35F, 0.70F);
constexpr constant float2 trace_ramp(0.02F, 0.18F);
constexpr constant float2 gate_ramp(0.18F, 0.52F);
constexpr constant float2 departure_ramp(0.28F, 0.68F);
constexpr constant float2 sampled_ramp(0.01F, 0.12F);
constexpr constant float2 certain_ramp(0.80F, 0.98F);
constexpr constant float2 possible_ramp(0.02F, 0.25F);
constexpr constant float marked_samples = 16.0F;
constexpr constant float2 contrast_ramp(0.0004F, 0.0025F);

constexpr constant uint certain_rings = 2U;
constexpr constant uint furthest_ring = 16U;
constexpr constant metal::array<Ring, 5> sky_rings{{{1, 1.4F}, {2, 1.0F}, {5, 0.50F}, {10, 0.20F}, {int(furthest_ring), 0.07F}}};
constexpr constant metal::array<int2, 8> directions{{int2(1, 0), int2(-1, 0), int2(0, 1), int2(0, -1), int2(1, 1), int2(-1, 1), int2(1, -1), int2(-1, -1)}};
constexpr constant metal::array<float2, 8> places_above{
    {float2(0.0F, -0.04F), float2(0.0F, -0.09F), float2(0.0F, -0.16F), float2(0.0F, -0.25F), float2(0.0F, -0.38F), float2(0.0F, -0.55F), float2(-0.06F, -0.12F), float2(0.06F, -0.12F)}
};
constexpr constant float enough_sky = 0.18F;
constexpr constant float enough_ground = 0.12F;
constexpr constant float connected_reach = 0.8F;
constexpr constant float least_contrast = 1e-8F;
constexpr constant float guide_selectivity = 5.0F;
constexpr constant float least_similarity = 0.20F;
constexpr constant float luma_tolerance = 0.08F;
constexpr constant float likely_sky = 0.45F;

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto risen(const float2 ramp, const float level) -> float { return smootherstep(ramp.x, ramp.y, level); }

inline auto shows(const Appearance form, const float3 lab, const float gradient) -> bool { return gradient < form.gradient && metal::all(lab >= form.low && lab <= form.high); }

// --- [MATTES]

inline auto marked(const metal::texture2d<float> matte, const float2 share) -> float {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    return metal::is_null_texture(matte) ? NAN : metal::saturate(matte.sample(linear, share).r);
}

inline auto decided(const float likeness, const float marking) -> float2 {
    const float certain = metal::isnan(marking) ? 0.0F : risen(certain_ramp, marking);
    const float possible = metal::isnan(marking) ? 1.0F : risen(possible_ramp, marking);
    return float2(metal::clamp(likeness, certain, possible), certain);
}

// --- [REGIONS]

inline auto coarse_bounds(const int2 cell, const int2 extent, const int halo = 0) -> Pixel_region {
    const int2 start = cell * int(sky_coarse_stride);
    return {metal::max(start - halo, int2(0)), metal::min(start + int(sky_coarse_stride) + halo, extent)};
}

inline auto borders(const metal::array<float4, 9>& samples) -> bool {
    const float4 corners(samples[0].r, samples[2].r, samples[6].r, samples[8].r);
    const float4 sides(samples[1].r, samples[3].r, samples[5].r, samples[7].r);
    return metal::any(corners != samples[4].r || sides != samples[4].r);
}

// --- [COLOR]

inline auto sky_color(const float4 texel) -> float3 {
    const float3 positive = metal::max(texel.rgb, 0.0F);
    const float peak = channel_range(positive).y;
    const float alpha = metal::min(texel.a, 1.0F);
    constexpr float room = highlight_ceiling - 1.0F;
    const float eased = peak > alpha ? (highlight_ceiling - room * room * alpha / (peak - (1.0F - room) * alpha)) / peak : 1.0F / alpha;
    return present(eased * positive, texel.a > 0.0F && present(texel));
}

inline auto sky_lab(const float3 rgb) -> float3 { return present(rgb) ? rgb_to_oklab(rgb) : rgb; }

inline auto local_gradient(const metal::texture2d<float, metal::access::read> frame, const int2 position, const float3 center, const int step) -> float {
    const auto seen = [&](const int2 axis) {
        const int2 at = metal::clamp(position + axis, int2(0), int2(texture_extent(frame)) - 1);
        const float3 lab = metal::any(at != position) ? sky_lab(sky_color(frame.read(uint2(at)))) : center;
        return present(lab) ? float4(lab, metal::length(float2(at - position))) : float4(center, 0.0F);
    };
    const auto gradient = [&](const int2 axis) {
        const metal::float2x4 ends(seen(axis), seen(-axis));
        const float3 change = (ends[0].xyz - ends[1].xyz) * safe_div(float(2 * step), ends[0].w + ends[1].w);
        return metal::abs(change.x) + 2.0F * metal::length(change.yz);
    };
    return gradient(int2(step, 0)) + gradient(int2(0, step));
}

struct Sky_mode {
    float3 mean;
    float3 deviation;
    float2 noted;

    static auto of(const metal::texture2d<float, metal::access::read> profile, const int mode) -> Sky_mode {
        const auto [center, spread] = clamped_pair<2, 1>(profile, int2(2 * mode, 0));
        return {center.xyz, float3(center.w, spread.xy), spread.zw};
    }

    auto known() const -> bool { return present(mean) && present(deviation) && present(noted); }

    auto distance_squared(const float3 lab, const float vertical, const bool night) const -> float {
        const float target = night ? mean.x : mean.x + horizon_rise * metal::max(horizon_light - mean.x, 0.0F) * vertical;
        const float3 start(target, mean.yz);
        const float3 offset = lab - start;
        const bool lighter = offset.x >= 0.0F;
        const bool yellowed = lab.z > yellow;
        const float darker = metal::max(deviation.x, darker_deviation);
        const float by_day = lighter ? lighter_reach * deviation.x : lab.z <= metal::min(mean.z + pale, faint_blue) ? darker : deviation.x;
        const float by_night = deviation.x * (lighter && !yellowed && lab.x <= night_glow ? night_glow_reach : 1.0F);
        const Blue_reach reach = night ? blue_by_night : blue_by_day;
        const float blue = (night ? yellowed : mean.z > yellow) ? reach.yellowed : offset.z < 0.0F ? reach.bluer : lab.z > pale ? reach.paler : reach.neutral;
        const float direct = metal::length_squared(safe_div(offset, float3(night ? by_night : by_day, deviation.y, blue * deviation.z)));
        const auto clouded = [&] {
            const float3 span = cloud_white - start;
            const float3 delta = lab - metal::mix(start, cloud_white, metal::saturate(safe_div(metal::dot(offset, span), metal::length_squared(span))));
            const float light = delta.x >= 0.0F ? metal::max(lighter_reach * deviation.x, cloud_deviation.x) : darker;
            return metal::length_squared(
                safe_div(delta, float3(light, metal::max(deviation.y, cloud_deviation.y), yellowed ? cloud_yellow * deviation.z : metal::max(deviation.z, cloud_deviation.z))));
        };
        const bool white = !yellowed || (lab.x >= horizon_light && lab.z <= 2.0F * yellow);
        return !night && mean.z < cloudy_blue && white && lab.x >= target - cloud_shadow ? metal::min(direct, clouded()) : direct;
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel, required_threads_per_threadgroup(sky_profile_threads, 1, 1)]] void sky_profile(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    metal::texture2d<float> matte [[texture(2)]],
    constant imaging_sky& settings [[buffer(0)]],
    const uint index [[thread_index_in_threadgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]],
    const uint waves [[simdgroups_per_threadgroup]]) {
    constexpr uint threads = sky_profile_threads;
    threadgroup metal::atomic_uint histogram[profile_bins];
    threadgroup ushort2 cumulative[profile_bins];
    threadgroup metal::float2x4 scratch[threads];
    threadgroup metal::float2x4 merged;
    const uint2 extent = texture_extent(frame);
    const int step = int(metal::max(extent.y / profile_lines, 1U));
    const Sample_sequence sites{0U, 0U, 0U, sequence_depth(threads * profile_samples)};
    const auto place = [&](const float2 uv) { return metal::min(uint2(uv * float2(extent)), extent - 1U); };
    const auto site = [&](const uint sample) { return sites(index * profile_samples + sample).square; };
    cumulative_histogram(histogram, cumulative, {index, threads}, wave, [&](const auto vote) {
        const auto counted = [&](const float2 uv, const ushort2 votes) {
            const float level = sky_lab(sky_color(frame.read(place(uv)))).x;
            return metal::isfinite(level) ? vote(uint(metal::saturate(level) * float(profile_bins - 1U) + 0.5F), as_type<uint>(votes)) : 0U;
        };
        each(Steps<profile_samples>(), [&](const uint sample) { return counted(site(sample), ushort2(1, 0)); });
        return each(Steps<profile_samples / 2U>(), [&](const uint sample) {
            const float2 uv = sites(index * (profile_samples / 2U) + sample, 1U).square;
            return counted(float2(uv.x, metal::mix(ground_start, 1.0F, uv.y)), ushort2(0, 1));
        });
    });
    const auto percentile = [&](const uint plane, const float share) {
        const auto read = [&](const uint at) { return uint(cumulative[at][plane]); };
        return read(profile_bins - 1U) > 0U ? float(histogram_rank(profile_bins, share, read)) / float(profile_bins - 1U) : 0.0F;
    };
    const float brightest = percentile(0U, bright_share);
    const float brightest_below = percentile(1U, bright_ground_share);
    const bool matted = !metal::is_null_texture(matte);
    const auto classified = [&](const uint sample) __attribute__((always_inline)) {
        const float2 share = site(sample) * float2(1.0F, matted ? 1.0F : settings.band);
        const uint2 at = place(share);
        const float3 rgb = sky_color(frame.read(at));
        const float3 lab = sky_lab(rgb);
        const auto stated = [&] { return !present(lab) || marked(matte, share) < certain_ramp.x ? 0.0F : shows(blue_night, lab, 0.0F) || shows(black_night, lab, 0.0F) ? -1.0F : 1.0F; };
        const bool foliage = rgb.g > foliage_excess * metal::max(rgb.r, rgb.b) && lab.y < foliage_green;
        const float gradient = present(lab) && !foliage ? local_gradient(frame, int2(at), lab, step) : NAN;
        const bool overcast = shows(overcast_day, lab, gradient) && lab.x >= brightest - overcast_margin && lab.x - brightest_below >= overcast_margin;
        const bool sunset = shows(warm_sunset, lab, gradient) && metal::length(lab.yz) >= sunset_chroma;
        const float seen = shows(clear_day, lab, gradient) || overcast || sunset ? 1.0F : -float(shows(blue_night, lab, gradient) || shows(black_night, lab, gradient));
        const float kind = matted ? stated() : seen;
        return kind != 0.0F ? float4(lab, kind) : float4(0.0F);
    };
    const metal::array<float4, profile_samples> samples{{classified(0U), classified(1U), classified(2U), classified(3U)}};
    const auto summed = [&](const auto term) __attribute__((always_inline)) {
        const metal::float2x4 own = term(samples[0]) + term(samples[1]) + term(samples[2]) + term(samples[3]);
        return group_sum(own, scratch, merged, {wave, waves});
    };
    const auto split = [](const float4 value, const bool first, const bool second) { return metal::float2x4(first ? value : float4(0.0F), second ? value : float4(0.0F)); };
    const metal::float2x4 kinds = summed([&](const float4 sample) { return split(float4(sample.xyz, 1.0F), sample.w > 0.0F, sample.w < 0.0F); });
    const bool night = kinds[1].w > kinds[0].w && kinds[1].w >= night_samples;
    const float4 chosen = kinds[int(night)];
    const float total = metal::max(chosen.w, 1.0F);
    const float3 mean = chosen.xyz / total;
    const auto moments = [&](const float3 first_center, const float3 second_center, const bool squared) __attribute__((always_inline)) {
        return summed([&](const float4 sample) {
            const float3 from_first = sample.xyz - first_center;
            const float3 from_second = sample.xyz - second_center;
            const bool kept = sample.w == (night ? -1.0F : 1.0F);
            const bool first = metal::length_squared(from_first * mode_axes) <= metal::length_squared(from_second * mode_axes);
            const float3 delta = first ? from_first : from_second;
            return split(float4(squared ? delta * delta : sample.xyz, 1.0F), kept && first, kept && !first);
        });
    };
    const auto spread = [](const float4 moment, const float3 most) { return metal::clamp(metal::sqrt(moment.xyz / metal::max(moment.w, 1.0F)), least_deviation, most); };
    const auto center = [&](const float4 moment) __attribute__((always_inline)) { return moment.w > 0.0F ? moment.xyz / moment.w : mean; };
    const float3 deviation = spread(moments(mean, mean, true)[0], whole_deviation);
    const auto fitted = [&] {
        const float3 offset = deviation * mode_offset;
        return fold(Steps<profile_fits>(), moments(mean - offset, mean + offset, false), [&](const uint, const metal::float2x4 held) { return moments(center(held[0]), center(held[1]), false); });
    };
    const metal::float2x4 fit = night || chosen.w == 0.0F ? metal::float2x4(0.0F) : fitted();
    const metal::float2x3 centers(center(fit[0]), center(fit[1]));
    const bool bimodal = metal::length((centers[1] - centers[0]) * mode_axes) > mode_separation && metal::min(fit[0].w, fit[1].w) / total >= mode_share;
    const metal::float2x4 variance = bimodal ? moments(centers[0], centers[1], true) : metal::float2x4(0.0F);
    each_share<sky_modes>(sky_modes, {index, threads}, [&](const uint mode) {
        const float3 reach = bimodal ? spread(variance[int(mode)], mode_deviation) : deviation;
        const float presence = matted ? float(chosen.w >= marked_samples) : risen(presence_ramp, chosen.w / float(profile_samples * threads));
        const float2 noted = mode == 0U ? float2(presence, float(night)) : float2(float(bimodal), brightest);
        output.write(float4(bimodal ? centers[int(mode)] : mean, reach.x), uint2(2U * mode, 0U));
        output.write(float4(reach.yz, noted), uint2(2U * mode + 1U, 0U));
    });
}

[[kernel]] void sky_key(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    metal::texture2d<float, metal::access::read> profile [[texture(2)]],
    metal::texture2d<float> matte [[texture(3)]]) {
    const uint2 position = grid_position();
    const float marking = marked(matte, shading::sample_position(position) / float2(texture_extent(frame)));
    const Sky_mode first = Sky_mode::of(profile, 0);
    const bool night = first.noted.y > 0.5F;
    const float3 rgb = sky_color(frame.read(position));
    const auto keyed = [&] {
        const Sky_mode second = Sky_mode::of(profile, 1);
        const float3 lab = rgb_to_oklab(rgb);
        const auto distance_to = [&](const Sky_mode mode) { return mode.distance_squared(lab, (float(position.y) + 0.5F) / float(frame.get_height()), night); };
        const float nearest = second.noted.x > 0.5F && second.known() ? metal::min(distance_to(first), distance_to(second)) : distance_to(first);
        const float foliage = risen(leaf_excess_ramp, safe_div(rgb.g, metal::max(rgb.r, rgb.b))) * risen(leaf_green_ramp, lab.y);
        return float4(decided(first.noted.x * risen(likeness_ramp, metal::sqrt(nearest)) * (1.0F - foliage), marking), float(!night && shows(blue_pocket, lab, 0.0F)), 1.0F);
    };
    output.write(!present(rgb) ? float4(0.0F, 0.0F, 0.0F, 1.0F) : first.known() ? keyed() : float4(decided(0.0F, marking), 0.0F, 1.0F), position);
}

[[kernel]] void sky_coarse(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> key [[texture(1)]]) {
    constexpr uint widest = uint(sky_coarse_stride) + 2U;
    const uint2 position = grid_position();
    const Pixel_region region = coarse_bounds(int2(position), int2(texture_extent(key)), 1);
    const uint2 span = uint2(metal::max(region.end - region.first, int2(0)));
    const uint pairs = (span.x + 1U) / 2U;
    const float4 sums = fold(Steps<widest * widest / 2U>(pairs * span.y), float4(0.0F), [&](const uint tap, const float4 held) {
        const int2 at = region.first + int2(uint2(2U * (tap % pairs), tap / pairs));
        const auto [left, right] = clamped_pair<2, 1>(key, at);
        const bool paired = at.x + 1 < region.end.x;
        const float2 stored(left.r, paired ? right.r : 0.0F);
        const float2 likeness = metal::select(float2(0.0F), stored, metal::isfinite(stored));
        const float2 likely = float2(likeness > likely_sky);
        return held + float4(likeness.x + likeness.y, metal::dot(likeness, likely), likely.x + likely.y, left.g + (paired ? right.g : 0.0F));
    });
    const float area = float(span.x * span.y);
    output.write(float4(risen(coarse_ramp, safe_div(sums.z, area)) * safe_div(sums.y, sums.z), safe_div(sums.x, area), safe_div(sums.w, area), 1.0F), position);
}

[[kernel]] void sky_sweep(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> mask [[texture(1)]],
    metal::texture2d<float, metal::access::read> reached [[texture(2)]],
    constant imaging_sky& sky [[buffer(0)]],
    constant uint& heading [[buffer(1)]]) {
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(output);
    const bool across = heading < 2U;
    const bool reverse = (heading & 1U) != 0U;
    const uint2 oriented = across ? position : position.yx;
    const uint length = across ? extent.x : extent.y;
    const float adjacent = metal::powr(sky.retention, 1.0F / float(metal::max(length - 1U, 1U)));
    static_cast<void>(fold(Steps<sky_sweep_texels>(oriented.x == 0U ? length : 0U), 0.0F, [&](const uint step, const float carry) {
        const uint2 along(reverse ? length - 1U - step : step, oriented.y);
        const uint2 cell = across ? along : along.yx;
        const float4 likely = mask.read(cell);
        const float2 stored(likely.r, metal::is_null_texture(reached) ? likely.b : reached.read(cell).r);
        const auto [open, prior] = metal::select(float2(0.0F), stored, metal::isfinite(stored));
        const float next = metal::max(cell.y == 0U ? open : metal::min(prior, open), metal::min(carry * adjacent, open));
        output.write(float4(float3(next), 1.0F), cell);
        return next;
    }));
}

[[kernel]] void sky_matte(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    metal::texture2d<float, metal::access::read> key [[texture(2)]],
    metal::texture2d<float> reached [[texture(3)]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    constexpr float stride = float(sky_coarse_stride);
    const uint2 position = grid_position();
    const int2 extent = int2(texture_extent(key));
    const int2 center = int2(position);
    const int2 coarse_limit = int2(texture_extent(reached)) - 1;
    const auto coarse_cell = [&](const int2 pixel) { return metal::clamp(pixel / int(sky_coarse_stride), int2(0), coarse_limit); };
    const auto reach_at = [&](const float2 pixel) {
        const auto [first, end] = coarse_bounds(coarse_limit, extent);
        const float2 inner = float2(coarse_limit) - 0.5F;
        const float2 beyond = pixel - stride * inner;
        const float2 edge = inner + beyond / metal::max(0.5F * float2(first + end) - stride * inner, 1.0F);
        return reached.sample(linear, metal::select(pixel / stride, edge, beyond > 0.0F && coarse_limit > 0)).r;
    };
    const float2 point = shading::sample_position(position);
    const float4 texel = frame.read(position);
    const float3 color = sky_color(texel);
    const float3 light = unpremultiply(texel).rgb;
    const float4 own = key.read(position);
    const float connected = reach_at(point);
    const auto coverage = [&] {
        const float luma = luminance(color);
        const auto visible = [&](const int2 target, const float3 seen) {
            const float other = luminance(seen);
            const int2 offset = target - center;
            const int2 reach = metal::abs(offset);
            const uint spans = (uint(metal::max(reach.x, reach.y)) + 1U) / 2U;
            const auto unobstructed = [&](const uint step, const bool) {
                const int2 at = center + int2(metal::rint(float2(offset) * (float(step + 1U) / float(spans))));
                const float passed = luminance(sky_color(frame.read(uint2(at))));
                return passed >= metal::min(luma, other) - luma_tolerance && passed <= metal::max(luma, other) + luma_tolerance;
            };
            return fold(Steps<furthest_ring>(metal::subsat(spans, 1U)), metal::isfinite(other), unobstructed, [](const bool clear) { return clear; });
        };
        const float above = risen(
            above_ramp, fold(Steps<uint(places_above.size())>(), connected, [&](const uint tap, const float held) { return metal::max(held, reach_at(point + places_above[tap] * float2(extent))); }));
        const auto pocket = [&](const float4 sample) { return sample.b * risen(pocket_ramp, sample.r) * above; };
        const float local_reach = fold(Steps<4U>(), connected, [&](const uint tap, const float held) {
            const int2 cell = metal::clamp(coarse_cell(center) - directions[tap], int2(0), coarse_limit);
            const float reach = reached.read(uint2(cell)).r;
            const auto linked = [&] {
                const auto [first, end] = coarse_bounds(cell, extent);
                const int2 middle = (first + end) / 2;
                return visible(middle, sky_color(frame.read(uint2(middle)))) ? reach : held;
            };
            return reach > held ? linked() : held;
        });
        const auto included = [&](const int2 at, const float weight, const metal::float2x4 held) {
            const float4 sample = key.read(uint2(at));
            const float candidate = risen(candidate_ramp, sample.r);
            const float sky = candidate > 0.0F ? candidate * risen(reached_ramp, metal::max(reached.read(uint2(coarse_cell(at))).r, pocket(sample))) : 0.0F;
            const float ground = 1.0F - risen(trace_ramp, sample.r);
            const auto gathered = [&] {
                const float4 neighbor = frame.read(uint2(at));
                const float3 guide = sky_color(neighbor);
                const float4 sampled(unpremultiply(neighbor).rgb, 1.0F);
                const float similarity = ground > 0.0F ? metal::mix(1.0F, metal::exp(-guide_selectivity * metal::length_squared(color - guide)), 1.0F - least_similarity) : 0.0F;
                const float2 covered = metal::saturate(neighbor.a) * weight * float2(sky, ground * similarity);
                return present(sampled) && visible(at, guide) ? held + metal::float2x4(covered.x * sampled, covered.y * sampled) : held;
            };
            return sky > 0.0F || ground > 0.0F ? gathered() : held;
        };
        const auto ringed = [&](const uint ring, const metal::float2x4 prior) {
            const Ring band = sky_rings[ring];
            return fold(Steps<uint(directions.size())>(), prior, [&](const uint tap, const metal::float2x4 held) {
                const int2 heading = directions[tap];
                const int2 at = center + heading * (metal::all(heading != 0) ? metal::max(band.radius * 7 / 10, 1) : band.radius);
                return metal::all(at >= 0 && at < extent) ? included(at, band.weight, held) : held;
            });
        };
        const metal::float2x4 sums = fold(
            Steps<uint(sky_rings.size()) - certain_rings>(),
            fold(Steps<certain_rings>(), metal::float2x4(0.0F), ringed),
            [&](const uint ring, const metal::float2x4 held) { return ringed(certain_rings + ring, held); },
            [](const metal::float2x4 held) { return held[0].w < enough_sky || held[1].w < enough_ground; });
        const auto averaged = [&](const float4 sum) { return sum.w > 0.0F ? sum.rgb / sum.w : light; };
        const float3 sky = averaged(sums[0]);
        const float3 ground = averaged(sums[1]);
        const float scale = metal::max(1.0F, channel_range(metal::max3(metal::abs(light), metal::abs(sky), metal::abs(ground))).y);
        const float3 span = sky / scale - ground / scale;
        const float3 offset = light / scale - ground / scale;
        const float length_squared = metal::length_squared(span);
        const float share = metal::saturate(safe_div(metal::dot(offset, span), length_squared));
        const float departure = metal::length(offset - share * span) / metal::sqrt(metal::max(length_squared, least_contrast));
        const float mixed = risen(sampled_ramp, sums[0].w) * risen(sampled_ramp, sums[1].w) * risen(contrast_ramp, length_squared) * (1.0F - risen(departure_ramp, departure));
        const float gate = risen(gate_ramp, metal::max3(local_reach, pocket(own), risen(trace_ramp, sums[0].w)));
        return (present(span) && present(offset) ? metal::mix(own.r, share, mixed) : own.r) * gate;
    };
    const bool solid = own.r == 0.0F || (own.r == 1.0F && connected >= connected_reach);
    const auto matte = [&] { return float4(solid && !borders(clamped_window(key, center, own)) ? own.r : coverage(), rgb_to_oklab(color)); };
    output.write(present(color) ? matte() : float4(0.0F, float3(NAN)), position);
}

[[kernel]] void sky_refine(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    metal::texture2d<float, metal::access::read> matte [[texture(2)]]) {
    constexpr float3 color_axes(1.0F, 6.0F, 6.0F);
    constexpr float color_variance = 0.00045F;
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(matte);
    const uint2 size = texture_extent(frame);
    const float4 pixel = frame.read(position);
    const bool aligned = metal::all(size == extent);
    const auto refined = [&] {
        const float2 site = shading::sample_position(position) * (aligned ? float2(1.0F) : float2(extent) / float2(size));
        const int2 center = int2(metal::min(uint2(site), extent - 1U));
        const auto samples = clamped_window(matte, center, matte.read(uint2(center)));
        const float4 own = samples[4];
        const auto bilateral = [&] {
            const float3 lab = aligned ? own.gba : rgb_to_oklab(sky_color(pixel));
            const float2 sums = fold(Steps<9U>(), float2(0.0F), [&](const uint tap, const float2 held) {
                const int2 at = center + int2(tap % 3U, tap / 3U) - 1;
                const float4 value = samples[tap];
                const float3 delta = value.gba - lab;
                const float weight = metal::exp(-metal::dot(delta * delta, color_axes) / color_variance) / (1.0F + 0.5F * metal::distance_squared(site, float2(at) + 0.5F));
                return metal::all(at >= 0 && at < int2(extent)) && present(value) ? held + weight * float2(value.r, 1.0F) : held;
            });
            return sums.y > 0.0F ? metal::saturate(sums.x / sums.y) : own.r;
        };
        return borders(samples) ? bilateral() : own.r;
    };
    output.write(float4(float3(pixel.a > 0.0F && present(pixel) ? refined() : 0.0F), 1.0F), position);
}
