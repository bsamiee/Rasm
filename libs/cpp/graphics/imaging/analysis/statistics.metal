#include "graphics/imaging/color/dither.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "statistics.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint palette_capacity = 256U;
constexpr constant uint tone_bins = 64U;
constexpr constant float display_gamma = 2.2F;

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto inside(const Sample_region region, const uint2 position) -> bool {
    const int2 at = int2(position);
    return metal::all(at >= int2(region.left, region.top) && at < int2(region.right, region.bottom));
}

auto covered_color(const float4 texel, const uint stored) -> float4 {
    const float4 color = stored != 0U ? unpremultiply_translucent(texel) : texel;
    return color.a > 0.0F && present(color) ? color : float4(0.0F);
}

auto sampled(const metal::texture2d<float, metal::access::read> source, const Sample_region region, const uint2 position, const uint stored = 0U) -> float4 {
    return inside(region, position) && metal::all(position < texture_extent(source)) ? covered_color(source.read(position), stored) : float4(0.0F);
}

auto measured(const metal::texture2d<float, metal::access::read> source, const uint2 position, const Luminance_samples parameters) -> float4 {
    const float4 color = sampled(source, parameters.region, position, parameters.stored);
    const float level = parameters.greatest != 0U ? channel_range(color.rgb).y : metal::dot(color.rgb, float3(parameters.weights));
    const float value = parameters.logarithmic != 0U ? metal::log2(metal::max(level, parameters.floor)) : level;
    return color.a > 0.0F && metal::isfinite(level) ? float4(float3(value), 1.0F) : float4(float3(parameters.uncovered), 0.0F);
}

auto measured(const metal::texture2d<float, metal::access::read> source, const uint2 position, const Color_samples parameters) -> float4 {
    const float4 color = sampled(source, parameters.region, position, parameters.stored);
    return float4(parameters.chroma != 0U ? float3(chroma(color.rgb), 0.0F, 0.0F) : color.rgb, float(color.a > 0.0F));
}

auto measured(const metal::texture2d<float, metal::access::read> source, const uint2 position, const Chromatic_band band) -> float4 {
    const float4 color = sampled(source, band.region, position);
    const float2 level = metal::max(float2(metal::dot(color.rgb, float3(band.luminance)), chroma(color.rgb)), 0.0F);
    const float2 exponent(band.luminance_power, band.chroma_power);
    const float2 power = metal::select(metal::powr(level, exponent), float2(1.0F), exponent == 0.0F);
    const float weight = color.a > 0.0F ? metal::max(metal::fma(band.gain, power.x * power.y, band.offset), 0.0F) : 0.0F;
    const float4 sample = weight * float4(color.rgb, 1.0F);
    return present(sample) ? sample : float4(0.0F);
}

auto measured(const metal::texture2d<float, metal::access::read> values, const uint2, const Reduced_value parameters) -> float4 {
    const float4 first = values.read(uint2(0U));
    const auto greatest = [&] { return values.read(uint2(1U, 0U)); };
    switch (parameters.reduced) {
    case reduction_mean:
        return first.a > 0.0F ? float4(first.rgb / first.a, first.a) : float4(0.0F);
    case reduction_minimum:
        return float4(first.rgb, greatest().a);
    case reduction_maximum:
        return greatest();
    }
}

auto measured(const metal::texture2d<float, metal::access::read> source, const uint2 position, const Clipping_samples parameters) -> float4 {
    const float4 color = covered_color(source.read(position), parameters.stored);
    const bool3 hit = metal::select(color.rgb < parameters.level, color.rgb >= parameters.level, bool3(parameters.above));
    return color.a > 0.0F ? float4(float3(hit), float(parameters.tallied == 0U || metal::any(hit))) : float4(0.0F);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [COLOR_MEASUREMENTS]

template <typename Parameters>
[[kernel]] void measured_texels(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> source [[texture(1)]], constant Parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(measured(source, position, parameters), position);
}

INSTANTIATE_KERNEL("luminance_samples", measured_texels, Luminance_samples);
INSTANTIATE_KERNEL("color_samples", measured_texels, Color_samples);
INSTANTIATE_KERNEL("chromatic_band", measured_texels, Chromatic_band);
INSTANTIATE_KERNEL("clipping_samples", measured_texels, Clipping_samples);
INSTANTIATE_KERNEL("reduced_value", measured_texels, Reduced_value);

[[kernel]] void difference_samples(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> reference [[texture(2)]],
    constant Color_samples& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 color = sampled(source, parameters.region, position, parameters.stored);
    const float4 other = sampled(reference, parameters.region, position, parameters.stored);
    const float3 delta = metal::abs(color.rgb - other.rgb);
    const float sum = delta.r + delta.g + delta.b;
    const bool covered = color.a > 0.0F && other.a > 0.0F && metal::isfinite(sum);
    output.write(covered ? float4(channel_range(delta).y, sum, 0.0F, 1.0F) : float4(0.0F), position);
}

// --- [TONE_DISTRIBUTION]

[[kernel, max_total_threads_per_threadgroup(tile_tone_threads)]] void tile_tones(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    constant Tile_tones_parameters& parameters [[buffer(0)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint index [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]],
    const uint waves [[simdgroups_per_threadgroup]]) {
    threadgroup metal::atomic_uint counts[tone_bins];
    threadgroup uint cumulative[tone_bins];
    threadgroup float2 extrema[group_waves];
    threadgroup float2 merged;
    const uint2 grid = uint2(parameters.columns, parameters.rows);
    const uint2 tile = grid_group(group, size);
    const uint2 extent = texture_extent(source);
    const auto boundary = [&](const uint2 at) { return at * extent / grid; };
    const uint2 start = boundary(tile);
    const uint2 span = boundary(tile + 1U) - start;
    const Worker worker{index, size.x * size.y};
    const auto reduce_luminance = [&](const auto initial, const auto accumulate) {
        constexpr uint samples_per_thread = (uint(tile_tone_pixels) + uint(tile_tone_threads) - 1U) / uint(tile_tone_threads);
        return fold_share<samples_per_thread>(span.x * span.y, worker, initial, [&](const uint offset, const auto held) __attribute__((always_inline)) {
            const float4 color = covered_color(source.read(start + uint2(offset % span.x, offset / span.x)), 1U);
            const float y = metal::dot(color.rgb, float3(parameters.luminance));
            return color.a > 0.0F && metal::isfinite(y) ? accumulate(held, metal::saturate(y)) : held;
        });
    };
    const auto extremes = [&] {
        const float2 none(-INFINITY);
        const auto greater = [](const float2 left, const float2 right) { return metal::max(left, right); };
        const float2 own = reduce_luminance(none, [](const float2 held, const float y) { return metal::max(held, float2(-y, y)); });
        const float2 ends = group_reduced(own, none, extrema, merged, {wave, waves}, [](const float2 value) { return metal::simd_max(value); }, greater);
        return float2(-ends.x, ends.y);
    };
    const auto ranked = [&] {
        cumulative_histogram(counts, cumulative, worker, wave, [&](const auto vote) {
            return reduce_luminance(0U, [&](const uint, const float y) { return vote(uint(metal::powr(y, 1.0F / display_gamma) * float(tone_bins - 1U) + 0.5F), 1U); });
        });
        const auto quantile = [&](const float share) {
            return metal::powr(float(histogram_rank(tone_bins, share, [&](const uint at) { return cumulative[at]; })) / float(tone_bins - 1U), display_gamma);
        };
        return index == 0U && cumulative[tone_bins - 1U] > 0U ? float2(quantile(parameters.low), quantile(parameters.high)) : float2(NAN);
    };
    const float2 tones = parameters.low == 0.0F && parameters.high == 1.0F ? extremes() : ranked();
    index == 0U ? output.write(present(tones) ? float4(tones, 0.0F, 1.0F) : float4(0.0F), tile) : void();
}

// --- [TEXTURE_DIGEST]

[[kernel]] void texture_digest(const metal::texture2d<float, metal::access::read> source [[texture(0)]],
    device metal::atomic_uint* digest [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]],
    const uint index [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    constexpr uint words = 4U;
    threadgroup metal::atomic_uint sums[words];
    const uint4 place = pcg(uint4(position, source.get_width(), source.get_height()));
    const uint4 partial = metal::simd_sum(pcg(as_type<uint4>(source.read(position)) ^ place));
    add_tallies(digest, sums, words, {index, size.x * size.y}, [&](const auto held) {
        each(Steps<words>(metal::simd_is_first() ? words : 0U), [&](const uint word) { return metal::atomic_fetch_add_explicit(&held[word], partial[word], metal::memory_order_relaxed); });
    });
}

// --- [EXPOSURE_METERING]

[[kernel]] void metering_samples(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> levels [[texture(1)]],
    metal::texture2d<float, metal::access::read> bounds [[texture(2)]],
    constant Metering_samples& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 level = levels.read(position);
    const bool kept = level.a > 0.0F && level.x >= bounds.read(uint2(0U)).x && level.x <= bounds.read(uint2(1U, 0U)).x;
    const float weight = kept ? metal::select(parameters.border, 1.0F, inside(parameters.center, position)) : 0.0F;
    output.write(weight * float4(float3(metal::log2(metal::max(level.x, parameters.floor))), 1.0F), position);
}

[[kernel]] void exposure_adapted(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> measured [[texture(1)]],
    metal::texture2d<float, metal::access::read> previous [[texture(2)]],
    constant Exposure_adaptation& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 seen = measured.read(position);
    const float4 held = previous.read(position);
    const float wanted = metal::clamp(seen.x, parameters.least, parameters.most);
    const float seconds = wanted > held.x ? parameters.brightening : parameters.darkening;
    const bool carried = held.a > 0.0F && metal::isfinite(held.x) && parameters.elapsed > 0.0F && seconds > 0.0F;
    const float level = carried ? metal::mix(wanted, held.x, metal::exp(-parameters.elapsed / seconds)) : wanted;
    output.write(seen.a > 0.0F ? float4(float3(level), 1.0F) : held, position);
}

// --- [PALETTE_ASSIGNMENT]

[[kernel]] void palette_labels(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> colors [[texture(1)]],
    metal::texture2d<float, metal::access::read> means [[texture(2)]],
    const uint index [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 centers[palette_capacity];
    const auto center_at = cached_table(centers, means, {index, size.x * size.y});
    const uint entries = means.get_width();
    const uint2 position = grid_position();
    const float4 color = colors.read(position);
    const auto distance = [&](const uint entry) {
        const float4 center = center_at(entry);
        return metal::select(INFINITY, metal::distance_squared(color.rgb, center.rgb), center.a > 0.0F);
    };
    const bool covered = color.a > 0.0F && present(color) && entries > 0U;
    const uint nearest = covered ? nearest_entry(entries, distance) : 0U;
    const bool found = covered && metal::isfinite(distance(nearest));
    output.write(found ? float4(float(nearest), shading::sample_position(position) / float2(texture_extent(output)), 1.0F) : float4(-1.0F, 0.0F, 0.0F, 0.0F), position);
}

// --- [CHART_SAMPLING]

[[kernel]] void chart_patches(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> source [[texture(1)]], constant Chart_patches& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const uint2 grid(uint(parameters.columns), output.get_width() / uint(parameters.columns));
    const uint2 taps = uint2(metal::clamp(int2(parameters.taps_across, parameters.taps_down), int2(1), int2(chart_patch_taps)));
    const float2 center = shading::sample_position(uint2(position.x % grid.x, position.x / grid.x)) / float2(grid);
    const float2 footprint = float2(int2(parameters.taps_across, parameters.taps_down)) / float2(parameters.sides);
    const float2 extent = float2(texture_extent(source));
    const metal::float4x4 homography = transform(parameters.homography);
    const float4 sum = fold(Steps<uint(chart_patch_taps * chart_patch_taps)>(taps.x * taps.y), float4(0.0F), [&](const uint index, const float4 held) {
        const float2 share = shading::sample_position(uint2(index % taps.x, index / taps.x)) / float2(taps) - 0.5F;
        const float4 mapped = homography * float4(center + share * footprint, 0.0F, 1.0F);
        const float2 point = mapped.xy / mapped.w;
        const float4 color = metal::all(point >= 0.0F && point < extent) ? covered_color(source.read(uint2(point)), 0U) : float4(0.0F);
        return held + float4(color.rgb, float(color.a > 0.0F));
    });
    output.write(float4(sum.rgb / metal::max(sum.a, 1.0F), sum.a), position);
}
