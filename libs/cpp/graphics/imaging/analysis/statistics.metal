#include "graphics/imaging/analysis/statistics.h"
#include "graphics/imaging/finish/dither.h"
#include "graphics/imaging/grid.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/sampling.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

// --- [SAMPLES]

auto inside(const Sample_region region, const uint2 position) -> bool {
    const int2 at = int2(position);
    return metal::all(at >= int2(region.left, region.top) && at < int2(region.right, region.bottom));
}

auto sampled(const metal::texture2d<float, metal::access::read> source, const Sample_region region, const uint2 position, const uint stored = 0U) -> float4 {
    const float4 texel = inside(region, position) && metal::all(position < texture_extent(source)) ? source.read(position) : float4(0.0F);
    const float4 color = stored != 0U ? unpremultiply_translucent(texel) : texel;
    return color.a > 0.0F && present(color) ? color : float4(0.0F);
}

auto measured(const metal::texture2d<float, metal::access::read> source, const uint2 position, const Luminance_samples parameters) -> float4 {
    const float4 color = sampled(source, parameters.region, position, parameters.stored);
    const float level = parameters.greatest != 0U ? metal::max3(color.r, color.g, color.b) : metal::dot(color.rgb, float3(parameters.weights));
    const float value = parameters.logarithmic != 0U ? metal::log2(metal::max(level, parameters.floor)) : level;
    return color.a > 0.0F && metal::isfinite(level) ? float4(float3(value), 1.0F) : float4(float3(parameters.uncovered), 0.0F);
}

auto measured(const metal::texture2d<float, metal::access::read> source, const uint2 position, const Color_samples parameters) -> float4 {
    const float4 color = sampled(source, parameters.region, position, parameters.stored);
    return float4(color.rgb, float(color.a > 0.0F));
}

auto measured(const metal::texture2d<float, metal::access::read> source, const uint2 position, const Chromatic_chroma_samples parameters) -> float4 {
    const float4 color = sampled(source, parameters.region, position);
    return float4(sat(color.rgb), 0.0F, 0.0F, float(color.a > 0.0F));
}

auto measured(const metal::texture2d<float, metal::access::read> source, const uint2 position, const Chromatic_band_parameters parameters) -> float4 {
    const float4 color = sampled(source, parameters.region, position);
    const auto weight = [&]() -> float {
        const float y = metal::dot(color.rgb, float3(parameters.luminance));
        switch (parameters.kind) {
        case chromatic_weight_code_uniform:
            return 1.0F;
        case chromatic_weight_code_powered: {
            const auto power = [](const float base, const float exponent) { return exponent == 0.0F ? 1.0F : metal::powr(metal::max(base, 0.0F), exponent); };
            return power(y, parameters.a) * power(sat(color.rgb), parameters.b) + parameters.c;
        }
        case chromatic_weight_code_linear_luma:
            return metal::max(parameters.a + parameters.b * y, 0.0F);
        }
    };
    const float w = color.a > 0.0F ? weight() : 0.0F;
    const float4 sample = float4(color.rgb * w, w);
    return present(sample) ? sample : float4(0.0F);
}

auto measured(const metal::texture2d<float, metal::access::read> values, const uint2, const Statistic_texel parameters) -> float4 {
    switch (parameters.reduced) {
    case reduction_mean: {
        const float4 total = values.read(uint2(0U));
        return total.a > 0.0F ? float4(total.rgb / total.a, total.a) : float4(0.0F);
    }
    case reduction_minimum:
        return float4(values.read(uint2(0U)).rgb, values.read(uint2(1U, 0U)).a);
    case reduction_maximum:
        return values.read(uint2(1U, 0U));
    }
}

auto measured(const metal::texture2d<float, metal::access::read> source, const uint2 position, const Lighting_levels parameters) -> float4 {
    const float4 color = source.read(position);
    const float level = metal::max(metal::dot(color.rgb, float3(parameters.weights)), parameters.floor);
    return color.a > 0.0F && present(color) && metal::isfinite(level) ? float4(level, level, 0.0F, 1.0F) : float4(0.0F, parameters.floor, 0.0F, 0.0F);
}

// --- [SCOPES]

auto cell(const float2 place, const int2 plot, const bool covered) -> float4 {
    const bool inside_plot = covered && metal::all(place >= 0.0F && place <= 1.0F);
    const float2 at = metal::min(metal::floor(place * float2(plot)), float2(plot - 1));
    return float4(inside_plot ? metal::fma(at.y, float(plot.x), at.x) : -1.0F, float3(0.0F));
}

auto measured(const metal::texture2d<float, metal::access::read> source, const uint2 position, const Waveform_parameters parameters) -> float4 {
    const float4 color = source.read(position);
    const float4 levels = present(float4(color.rgb, metal::dot(color.rgb, float3(parameters.luminance))), color.a > 0.0F);
    const float column = float(ulong(position.x) * uint(parameters.width) / source.get_width());
    const float4 rows = metal::clamp(metal::floor(levels * float(parameters.height)), 0.0F, float(parameters.height - 1));
    return metal::select(metal::fma(rows, float4(float(parameters.width)), float4(column)), float4(-1.0F), metal::isnan(levels));
}

auto measured(const metal::texture2d<float, metal::access::read> source, const uint2 position, const Vectorscope_parameters parameters) -> float4 {
    const float4 color = source.read(position);
    const float2 chroma = (transform(parameters.to_ypbpr) * float4(color.rgb, 1.0F)).yz;
    return cell(0.5F * safe_div(chroma, float2(parameters.reach)) + 0.5F, int2(parameters.width, parameters.height), color.a > 0.0F && present(color) && parameters.reach > 0.0F);
}

auto measured(const metal::texture2d<float, metal::access::read> source, const uint2 position, const Chromaticity_parameters parameters) -> float4 {
    const float4 color = source.read(position);
    const float3 xyz = (transform(parameters.to_xyz) * float4(color.rgb, 1.0F)).xyz;
    const float3 magnitude = metal::abs(xyz);
    const float3 scaled = xyz / metal::max(1.0F, metal::max3(magnitude.x, magnitude.y, magnitude.z));
    const float total = scaled.x + scaled.y + scaled.z;
    return cell(safe_div(scaled.xy, float2(total)), int2(parameters.width, parameters.height), color.a > 0.0F && present(color) && total > 0.0F);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <typename Parameters>
[[kernel]] void measured_texels(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> source [[texture(1)]], constant Parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(measured(source, position, parameters), position);
}

INSTANTIATE_KERNEL("luminance_samples", measured_texels, Luminance_samples);
INSTANTIATE_KERNEL("color_samples", measured_texels, Color_samples);
INSTANTIATE_KERNEL("chromatic_chroma", measured_texels, Chromatic_chroma_samples);
INSTANTIATE_KERNEL("chromatic_band", measured_texels, Chromatic_band_parameters);
INSTANTIATE_KERNEL("statistic_texel", measured_texels, Statistic_texel);
INSTANTIATE_KERNEL("lighting_levels", measured_texels, Lighting_levels);
INSTANTIATE_KERNEL("waveform", measured_texels, Waveform_parameters);
INSTANTIATE_KERNEL("vectorscope", measured_texels, Vectorscope_parameters);
INSTANTIATE_KERNEL("chromaticity", measured_texels, Chromaticity_parameters);

[[kernel]] void reach_samples(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> reference [[texture(2)]],
    constant Reach_samples& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 color = sampled(source, parameters.region, position, parameters.stored);
    const float4 other = sampled(reference, parameters.region, position, parameters.stored);
    const float3 delta = metal::abs(color.rgb - other.rgb);
    const float sum = delta.r + delta.g + delta.b;
    const bool covered = color.a > 0.0F && other.a > 0.0F && metal::isfinite(sum);
    output.write(covered ? float4(metal::max3(delta.r, delta.g, delta.b), sum, 0.0F, 1.0F) : float4(0.0F), position);
}

[[kernel, max_total_threads_per_threadgroup(256)]] void tile_tones(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    constant Tile_tones_parameters& parameters [[buffer(0)]],
    const uint2 tile [[threadgroup_position_in_grid]],
    const uint index [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]],
    const uint waves [[simdgroups_per_threadgroup]]) {
    constexpr uint bins = 64U;
    constexpr float display_gamma = 2.2F;
    threadgroup metal::atomic_uint counts[bins];
    threadgroup uint cumulative[bins];
    threadgroup float2 extrema[256U];
    threadgroup float2 merged;
    const uint2 grid = uint2(parameters.columns, parameters.rows);
    const uint2 extent = texture_extent(source);
    const auto boundary = [&](const uint2 at) { return uint2(ulong2(at) * ulong2(extent) / ulong2(grid)); };
    const uint2 start = boundary(tile);
    const uint2 span = boundary(tile + 1U) - start;
    const uint pixels = span.x * span.y;
    const uint stride = size.x * size.y;
    const auto luminance = [&](const uint offset) __attribute__((always_inline)) {
        const uint2 at = start + uint2(offset % span.x, offset / span.x);
        const float4 color = unpremultiply_translucent(source.read(at));
        const float y = metal::dot(color.rgb, float3(parameters.luminance));
        return present(metal::saturate(y), color.a > 0.0F && present(color) && metal::isfinite(y));
    };
    const auto observed = [&](const auto initial, const auto include) {
        return fold(index, pixels, stride, initial, [&](const uint offset, const auto held) {
            const float y = luminance(offset);
            return metal::isfinite(y) ? include(held, y) : held;
        });
    };
    const auto extremes = [&] {
        const float2 identity(INFINITY, -INFINITY);
        const auto combine = [](const float2 left, const float2 right) { return float2(metal::fmin(left.x, right.x), metal::fmax(left.y, right.y)); };
        const auto simd = [](const float2 value) { return float2(metal::simd_min(value.x), metal::simd_max(value.y)); };
        const float2 bounds = observed(identity, [&](const float2 held, const float y) { return combine(held, float2(y)); });
        return group_reduced(bounds, identity, extrema, merged, wave, waves, simd, combine);
    };
    const auto ranked = [&] {
        cumulative_histogram(counts, cumulative, index, stride, wave, [&](const auto vote) {
            return observed(0U, [&](const uint, const float y) { return vote(uint(metal::powr(y, 1.0F / display_gamma) * float(bins - 1U) + 0.5F), 1U); });
        });
        const auto quantile = [&](const float share) {
            const uint bin = histogram_rank(bins, share, [&](const uint at) { return cumulative[at]; });
            return metal::powr(float(bin) / float(bins - 1U), display_gamma);
        };
        return index == 0U && cumulative[bins - 1U] > 0U ? float2(quantile(parameters.low), quantile(parameters.high)) : float2(NAN);
    };
    const float2 tones = parameters.low == 0.0F && parameters.high == 1.0F ? extremes() : ranked();
    each(index, 1U, 1U, [&](const uint) { output.write(present(tones) ? float4(tones, 0.0F, 1.0F) : float4(0.0F), tile); });
}

[[kernel]] void texture_digest(const metal::texture2d<float, metal::access::read> source [[texture(0)]],
    device metal::atomic_uint* digest [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]],
    const uint index [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    threadgroup metal::atomic_uint sums[4];
    const uint stride = size.x * size.y;
    const uint4 place = pcg(uint4(position, source.get_width(), source.get_height()));
    const uint4 partial = metal::simd_sum(pcg(as_type<uint4>(source.read(position)) ^ place));
    each(index, 4U, stride, [&](const uint word) { metal::atomic_store_explicit(&sums[word], 0U, metal::memory_order_relaxed); });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(0U, metal::simd_is_first() ? 4U : 0U, 1U, [&](const uint word) { return metal::atomic_fetch_add_explicit(&sums[word], partial[word], metal::memory_order_relaxed); });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(index, 4U, stride, [&](const uint word) {
        return metal::atomic_fetch_add_explicit(&digest[word], metal::atomic_load_explicit(&sums[word], metal::memory_order_relaxed), metal::memory_order_relaxed);
    });
}

[[kernel]] void metering_samples(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> levels [[texture(1)]],
    metal::texture2d<float, metal::access::read> bounds [[texture(2)]],
    constant Metering_samples& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 level = levels.read(position);
    const bool kept = metal::all(bool3(level.a > 0.0F, level.x >= bounds.read(uint2(0, 0)).x, level.x <= bounds.read(uint2(1, 0)).x));
    const auto weighted = [&] {
        const float weight = metal::select(parameters.border, 1.0F, inside(parameters.center, position));
        return weight != 0.0F ? float4(float3(metal::log2(metal::max(level.x, parameters.floor))), 1.0F) * weight : float4(0.0F);
    };
    output.write(kept ? weighted() : float4(0.0F), position);
}

template <bool Combined>
[[kernel]] void clipping(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> source [[texture(1)]], constant Clipping_samples& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 pixel = source.read(position);
    const float4 color = Combined ? unpremultiply_translucent(pixel) : pixel;
    const bool3 hit = metal::select(color.rgb < parameters.level, color.rgb >= parameters.level, bool3(parameters.above));
    const bool covered = color.a > 0.0F && (!Combined || present(color));
    output.write(covered ? float4(float3(hit), float(!Combined || metal::any(hit))) : float4(0.0F), position);
}

INSTANTIATE_KERNEL("clipping_samples", clipping, false);
INSTANTIATE_KERNEL("clipping_tallies", clipping, true);

[[kernel]] void palette_labels(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> colors [[texture(1)]],
    metal::texture2d<float, metal::access::read> means [[texture(2)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint index [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 centers[256];
    const auto center_at = cached_table(centers, means, index, size.x * size.y);
    const uint entries = means.get_width();
    const uint2 position = grid_position(origin);
    const float4 color = colors.read(position);
    const auto distance = [&](const uint entry) {
        const float4 center = center_at(entry);
        return metal::select(INFINITY, metal::distance_squared(color.rgb, center.rgb), center.a > 0.0F);
    };
    const bool covered = color.a > 0.0F && present(color) && entries > 0U;
    const uint nearest = covered ? nearest_entry(entries, distance) : 0U;
    const bool found = covered && metal::isfinite(distance(nearest));
    const float2 place = (float2(position) + 0.5F) / float2(texture_extent(output));
    output.write(found ? float4(float(nearest), place, 1.0F) : float4(-1.0F, 0.0F, 0.0F, 0.0F), position);
}

[[kernel]] void lighting_gradients(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> levels [[texture(1)]],
    metal::texture2d<float, metal::access::read> across [[texture(2)]],
    metal::texture2d<float, metal::access::read> down [[texture(3)]],
    constant Lighting_gradients& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float covered = levels.read(position).a;
    const auto measured = [&] {
        const float2 gradient = float2(across.read(position).y, down.read(position).y);
        const float2 slope = metal::abs(gradient);
        const float magnitude = metal::length(gradient);
        const float3 moment = parameters.steepest != 0U ? float3(metal::max(slope.x, slope.y)) : magnitude * float3(gradient, magnitude);
        return present(gradient) && present(moment) ? covered * float4(moment, 1.0F) : float4(0.0F);
    };
    output.write(covered > 0.0F ? measured() : float4(0.0F), position);
}

[[kernel]] void lighting_band(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> sample [[texture(1)]],
    metal::texture2d<float, metal::access::read> levels [[texture(2)]],
    metal::texture2d<float, metal::access::read> ranks [[texture(3)]],
    constant Lighting_band& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 level = levels.read(position);
    const float2 band = metal::max(float2(ranks.read(uint2(uint(parameters.low), 0)).x, ranks.read(uint2(uint(parameters.high), 0)).x), parameters.floor);
    const bool banded = metal::all(bool3(level.a > 0.0F, level.y >= band.x, level.y <= band.y));
    const float weight = metal::select(0.0F, metal::select(1.0F, level.y - band.x, parameters.lifted != 0), banded);
    const auto shown = [&] { return parameters.placed != 0 ? float3(device_point(position, float2(texture_extent(output))), 0.0F) : sample.read(position).rgb; };
    output.write(weight > 0.0F ? float4(shown(), 1.0F) * weight : float4(0.0F), position);
}

[[kernel]] void reference_scene(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> highlights [[texture(1)]],
    constant Reference_scene& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const float2 point = device_point(position, float2(texture_extent(output)));
    const uint count = highlights.get_width() / 2U;
    const float3 ambient = (parameters.level + metal::max(metal::dot(point + 1.0F, float2(parameters.gradient)) / 2.0F, 0.0F)) * float3(parameters.tint);
    const float3 light = fold(0U, count, 1U, ambient, [&](const uint index, const float3 held) {
        const float4 shape = highlights.read(uint2(2U * index, 0U));
        const float glow = metal::fast::exp(-metal::distance_squared(point, shape.xy) * shape.z) * shape.w;
        return metal::fma(float3(glow), highlights.read(uint2(2U * index + 1U, 0U)).rgb, held);
    });
    const float cycle = point.y * parameters.blinds;
    const float phase = metal::fract(cycle / 2.0F);
    const float banded = parameters.blinds > 0.0F && (phase >= 0.5F || phase <= 0.0F) ? 0.45F : 1.0F;
    const float radius_squared = metal::length_squared(point);
    const float rim = parameters.rim == 0.0F ? 0.0F : metal::fast::powr(metal::saturate(metal::fast::sqrt(radius_squared) - 0.5F), 1.4F) * parameters.rim;
    const float vignette = 1.0F - metal::min(radius_squared, 1.0F) * parameters.vignette;
    output.write(float4((light * banded + rim) * vignette, 1.0F), position);
}

[[kernel]] void histogram_accumulate(metal::texture2d<float, metal::access::read> source [[texture(0)]],
    constant Histogram_accumulate& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    device metal::atomic_uint* bins [[buffer(2)]],
    const uint index [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    constexpr uint capacity = 256U;
    threadgroup metal::atomic_uint local_bins[4U * capacity];
    const float4 stored = source.read(grid_position(origin));
    const float4 color = parameters.alpha == metal_pixel_alpha_premultiplied ? unpremultiply_translucent(stored) : stored;
    const float4 levels = float4(color.rgb, metal::dot(color.rgb, float3(parameters.luminance)));
    const float4 positive = metal::max(levels, 0.0F);
    const float base = metal::log2(parameters.reference) + parameters.origin;
    const float4 logarithmic = metal::log2(metal::max(positive, parameters.floor)) - base;
    const float4 stops = metal::fma(float4(parameters.linear_span), metal::min(positive, parameters.floor) / parameters.floor, logarithmic);
    const uint stride = parameters.bins;
    const uint lanes = size.x * size.y;
    const bool4 counted = bool4(parameters.alpha == metal_pixel_alpha_opaque || (color.a > 0.0F && metal::isfinite(color.a))) && !metal::isnan(levels);
    const uint4 slots = uint4(0U, 1U, 2U, 3U) * stride + uint4(metal::select(float4(0.0F), metal::clamp(stops * parameters.bins_per_stop, 0.0F, float(stride - 1U)), counted));
    const auto accumulated = [&](const auto histogram) {
        const auto voted = [&](const uint plane) { return counted[plane] ? histogram_vote(histogram, slots[plane], 1U) : 0U; };
        each(0U, 4U, 1U, voted);
    };
    const auto gathered = [&] {
        each(index, 4U * stride, lanes, [&](const uint bin) { metal::atomic_store_explicit(&local_bins[bin], 0U, metal::memory_order_relaxed); });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        accumulated(&local_bins[0]);
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        each(index, 4U * stride, lanes, [&](const uint bin) {
            const uint tally = metal::atomic_load_explicit(&local_bins[bin], metal::memory_order_relaxed);
            return tally != 0U ? metal::atomic_fetch_add_explicit(&bins[bin], tally, metal::memory_order_relaxed) : 0U;
        });
    };
    stride <= capacity ? gathered() : accumulated(bins);
}

template <typename Channel>
[[kernel]] void histogram_counts(metal::texture2d<Channel, metal::access::write> output [[texture(0)]], constant metal_grid_origin& origin [[buffer(1)]], const device uint* bins [[buffer(2)]]) {
    const uint2 position = grid_position(origin);
    const uint4 slots = uint4(0U, 1U, 2U, 3U) * output.get_width() + position.x;
    output.write(metal::vec<Channel, 4>(uint4(bins[slots.x], bins[slots.y], bins[slots.z], bins[slots.w])), position);
}

INSTANTIATE_KERNEL("histogram_counts", histogram_counts, float);
INSTANTIATE_KERNEL("histogram_integer_counts", histogram_counts, uint);

[[kernel]] void chart_patches(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    constant Chart_patches& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const uint2 grid = uint2(uint(parameters.columns), output.get_width() / uint(parameters.columns));
    const uint2 taps = uint2(uint(parameters.taps_across), uint(parameters.taps_down));
    const float2 sides = float2(parameters.sides);
    const float2 center = (float2(position.x % grid.x, position.x / grid.x) + 0.5F) / float2(grid);
    const float2 extent = float2(texture_extent(source));
    const metal::float4x4 homography = transform(parameters.homography);
    const float4 first = homography * float4(center + (0.5F - float2(taps) / 2.0F) / sides, 0.0F, 1.0F);
    const metal::float2x4 stride = metal::float2x4(homography[0] / sides.x, homography[1] / sides.y);
    const auto tapped = [&](const uint2 tap) {
        const float4 mapped = metal::fma(float4(float(tap.y)), stride[1], metal::fma(float4(float(tap.x)), stride[0], first));
        const float2 point = mapped.xy / mapped.ww;
        const bool present = metal::all(point >= 0.0F && point < extent);
        const float4 sample = present ? source.read(uint2(point)) : float4(0.0F);
        return sample.a > 0.0F && metal::all(metal::isfinite(sample.rgb)) ? float4(sample.rgb, 1.0F) : float4(0.0F);
    };
    const auto compensated = [](const metal::float2x4 total, const float4 tap) {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
        const float4 value = tap - total[1];
        const float4 next = total[0] + value;
        const bool4 present = bool4(tap.a > 0.0F);
        return metal::float2x4(metal::select(total[0], next, present), metal::select(total[1], (next - total[0]) - value, present));
    };
    const float4 sum = fold_grid(taps, metal::float2x4(0.0F), [&](const uint2 tap, const metal::float2x4 total) { return compensated(total, tapped(tap)); })[0];
    output.write(float4(sum.rgb / metal::max(sum.a, 1.0F), sum.a), position);
}
