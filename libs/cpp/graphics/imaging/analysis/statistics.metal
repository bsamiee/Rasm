#include "graphics/imaging/analysis/statistics.h"
#include "graphics/imaging/finish/dither.h"
#include "graphics/imaging/grid.h"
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

template <typename Samples>
auto sampled(const metal::texture2d<float, metal::access::read> source, const Samples samples, const uint2 position) -> float4 {
    const float4 texel = inside(samples.region, position) ? source.read(position) : float4(0.0F);
    const float4 color = samples.stored != 0U ? unpremultiply_translucent(texel) : texel;
    return color.a > 0.0F && present(color) ? color : float4(0.0F);
}

auto chroma(const float3 rgb) -> float { return metal::max3(rgb.r, rgb.g, rgb.b) - metal::min3(rgb.r, rgb.g, rgb.b); }

template <bool Combined>
auto clipped(const float4 pixel, const Clipping_samples settings) -> float4 {
    const float4 color = Combined ? unpremultiply_translucent(pixel) : pixel;
    const bool3 hit = metal::select(color.rgb < settings.level, color.rgb >= settings.level, bool3(settings.above));
    const bool covered = color.a > 0.0F && (!Combined || present(color));
    return covered ? float4(float3(hit), float(!Combined || metal::any(hit))) : float4(0.0F);
}

// --- [SCOPES]

auto cell(const float2 place, const int2 plot, const bool present) -> float4 {
    const float2 at = metal::floor(place * float2(plot));
    return float4(metal::select(-1.0F, at.y * float(plot.x) + at.x, metal::all(bool2(present) && at >= 0.0F && at < float2(plot))), float3(0.0F));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void luminance_samples(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> source [[texture(1)]], constant Luminance_samples& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 color = sampled(source, parameters, position);
    const float level = metal::select(metal::dot(color.rgb, float3(parameters.weights)), metal::max3(color.r, color.g, color.b), parameters.greatest != 0);
    const float measured = parameters.logarithmic != 0 ? metal::log2(metal::max(level, parameters.floor)) : level;
    const bool4 covered = bool4(color.a > 0.0F && metal::isfinite(level));
    output.write(metal::select(float4(float3(parameters.uncovered), 0.0F), float4(float3(measured), 1.0F), covered), position);
}

[[kernel]] void color_samples(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> source [[texture(1)]], constant Color_samples& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 color = sampled(source, parameters, position);
    output.write(float4(color.rgb, float(color.a > 0.0F)), position);
}

[[kernel]] void reach_samples(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> reference [[texture(2)]],
    constant Reach_samples& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 color = sampled(source, parameters, position);
    const float4 other = sampled(reference, parameters, position);
    const float3 delta = metal::abs(color.rgb - other.rgb);
    const float peak = metal::max3(delta.r, delta.g, delta.b);
    const float sum = delta.r + delta.g + delta.b;
    const bool valid = color.a > 0.0F && other.a > 0.0F && metal::isfinite(sum);
    output.write(valid ? float4(peak, sum, 0.0F, 1.0F) : float4(0.0F), position);
}

[[kernel]] void chromatic_chroma(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    constant Chromatic_chroma_samples& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 color = sampled(source, Color_samples{parameters.region, 0U}, position);
    output.write(float4(chroma(color.rgb), 0.0F, 0.0F, float(color.a > 0.0F)), position);
}

[[kernel]] void chromatic_band(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    constant Chromatic_band_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 color = sampled(source, Color_samples{parameters.region, 0U}, position);
    const auto weight = [&]() -> float {
        const float y = metal::dot(color.rgb, float3(parameters.luminance));
        switch (parameters.kind) {
        case chromatic_weight_code_uniform:
            return 1.0F;
        case chromatic_weight_code_powered: {
            const auto power = [](const float base, const float exponent) { return exponent == 0.0F ? 1.0F : metal::powr(metal::max(base, 0.0F), exponent); };
            return power(y, parameters.a) * power(chroma(color.rgb), parameters.b) + parameters.c;
        }
        case chromatic_weight_code_linear_luma:
            return metal::max(parameters.a + parameters.b * y, 0.0F);
        }
    };
    const float w = color.a > 0.0F ? weight() : 0.0F;
    const float4 sample = float4(color.rgb * w, w);
    output.write(present(sample) ? sample : float4(0.0F), position);
}

[[kernel, max_total_threads_per_threadgroup(256)]] void tile_tones(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    constant Tile_tones_parameters& parameters [[buffer(0)]],
    const uint2 tile [[threadgroup_position_in_grid]],
    const uint index [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]],
    const uint lanes [[threads_per_simdgroup]]) {
    constexpr uint bins = 64U;
    threadgroup metal::atomic_uint counts[bins];
    threadgroup uint cumulative[bins];
    const uint2 grid = uint2(parameters.columns, parameters.rows);
    const uint2 extent = texture_extent(source);
    const uint2 start = tile * extent / grid;
    const uint2 span = (tile + 1U) * extent / grid - start;
    const uint pixels = span.x * span.y;
    const uint stride = size.x * size.y;
    const bool exact = parameters.low == 0.0F && parameters.high == 1.0F;
    const auto luminance = [&](const uint offset) __attribute__((always_inline)) {
        const uint2 at = start + uint2(offset % span.x, offset / span.x);
        const float4 color = unpremultiply_translucent(source.read(at));
        const float y = metal::dot(color.rgb, float3(parameters.luminance));
        return present(metal::saturate(y), color.a > 0.0F && present(color) && metal::isfinite(y));
    };
    each(index, exact ? 2U : bins, stride, [&](const uint bin) { metal::atomic_store_explicit(&counts[bin], exact && bin == 0U ? as_type<uint>(INFINITY) : 0U, metal::memory_order_relaxed); });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const auto extremes = [&] {
        const auto range = [&](const auto& self, const float2 bounds, const uint offset) -> float2 {
            const auto next = [&] {
                const float y = luminance(offset);
                return float2(metal::fmin(bounds.x, y), metal::fmax(bounds.y, y));
            };
            return offset < pixels ? self(self, next(), offset + stride) : bounds;
        };
        const float2 bounds = range(range, float2(INFINITY, 0.0F), index);
        const uint low = as_type<uint>(metal::simd_min(metal::abs(bounds.x)));
        const uint high = as_type<uint>(metal::simd_max(metal::abs(bounds.y)));
        const bool first = metal::simd_is_first();
        static_cast<void>(first ? metal::atomic_fetch_min_explicit(&counts[0], low, metal::memory_order_relaxed) : 0U);
        static_cast<void>(first ? metal::atomic_fetch_max_explicit(&counts[1], high, metal::memory_order_relaxed) : 0U);
    };
    const auto histogram = [&] {
        each(index, pixels, stride, [&](const uint offset) {
            const float y = luminance(offset);
            const auto bin = [&] { return metal::min(uint(metal::powr(y, 1.0F / 2.2F) * float(bins - 1U) + 0.5F), bins - 1U); };
            return metal::isfinite(y) ? metal::atomic_fetch_add_explicit(&counts[bin()], 1U, metal::memory_order_relaxed) : 0U;
        });
    };
    exact ? extremes() : histogram();
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const auto count = [&](const uint bin) __attribute__((always_inline)) { return metal::atomic_load_explicit(&counts[bin], metal::memory_order_relaxed); };
    const uint width = metal::min(stride, lanes);
    const auto prefix = [&](const auto& self, const uint start_bin, const uint prior) -> uint {
        const uint bin = start_bin + index;
        const uint value = bin < bins ? count(bin) : 0U;
        const uint through = prior + metal::simd_prefix_inclusive_sum(value);
        const uint total = metal::simd_shuffle(through, ushort(width - 1U));
        static_cast<void>(bin < bins ? cumulative[bin] = through : 0U);
        return start_bin + width < bins ? self(self, start_bin + width, total) : total;
    };
    static_cast<void>(!exact && index < width ? prefix(prefix, 0U, 0U) : 0U);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const auto tones = [&] {
        const auto quantile = [&](const float share) {
            const uint total = cumulative[bins - 1U];
            const uint rank = metal::clamp(uint(metal::ceil(share * float(total))), 1U, total);
            const uint bin = partition_point(0U, bins, [&](const uint at) { return cumulative[at] < rank; });
            return metal::powr(float(bin) / float(bins - 1U), 2.2F);
        };
        const auto ranked = [&] { return cumulative[bins - 1U] != 0U ? float2(quantile(parameters.low), quantile(parameters.high)) : float2(NAN); };
        const float2 bounds = exact ? as_type<float2>(uint2(count(0U), count(1U))) : ranked();
        return present(bounds) ? float4(bounds, 0.0F, 1.0F) : float4(0.0F);
    };
    each(index, 1U, 1U, [&](const uint) { output.write(tones(), tile); });
}

[[kernel]] void statistic_texel(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> values [[texture(1)]], constant Statistic_texel& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const auto measured = [&]() -> float4 {
        switch (parameters.reduced) {
        case reduction_mean: {
            const float4 low = values.read(uint2(0U));
            return low.a > 0.0F ? float4(low.rgb / low.a, low.a) : float4(0.0F);
        }
        case reduction_minimum:
            return float4(values.read(uint2(0U)).rgb, values.read(uint2(1U, 0U)).a);
        case reduction_maximum:
            return values.read(uint2(1U, 0U));
        }
    };
    output.write(measured(), position);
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

[[kernel]] void clipping_samples(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> source [[texture(1)]], constant Clipping_samples& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(clipped<false>(source.read(position), parameters), position);
}

[[kernel]] void clipping_tallies(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> source [[texture(1)]], constant Clipping_samples& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(clipped<true>(source.read(position), parameters), position);
}

[[kernel]] void palette_labels(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> colors [[texture(1)]],
    metal::texture2d<float, metal::access::read> means [[texture(2)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint index [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    constexpr uint capacity = 256U;
    threadgroup float4 centers[capacity];
    const uint entries = means.get_width();
    each(index, metal::min(entries, capacity), size.x * size.y, [&](const uint entry) { centers[entry] = means.read(uint2(entry, 0U)); });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const uint2 position = grid_position(origin);
    const float4 color = colors.read(position);
    const auto distance = [&](const uint entry) {
        const float4 center = entry < capacity ? centers[entry] : means.read(uint2(entry, 0U));
        return metal::select(INFINITY, metal::distance_squared(color.rgb, center.rgb), center.a > 0.0F);
    };
    const uint nearest = nearest_entry(color.a > 0.0F ? entries : 0U, distance, ~0U);
    const bool found = nearest < entries;
    const float2 place = (float2(position) + 0.5F) / float2(texture_extent(output));
    output.write(found ? float4(float(nearest), place, 1.0F) : float4(-1.0F, 0.0F, 0.0F, 0.0F), position);
}

[[kernel]] void lighting_levels(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> sample [[texture(1)]], constant Lighting_levels& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 color = sample.read(position);
    const float level = metal::max(metal::dot(color.rgb, float3(parameters.weights)), parameters.floor);
    const float covered = float(color.a > 0.0F);
    output.write(float4(level * covered, level, 0.0F, covered), position);
}

[[kernel]] void lighting_gradients(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> levels [[texture(1)]],
    metal::texture2d<float, metal::access::read> across [[texture(2)]],
    metal::texture2d<float, metal::access::read> down [[texture(3)]],
    constant Lighting_gradients& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float covered = levels.read(position).a;
    const float2 gradient = float2(across.read(position).y, down.read(position).y);
    const float2 slope = metal::abs(gradient);
    const float3 moment = parameters.steepest != 0 ? float3(metal::max(slope.x, slope.y)) : [&](const float magnitude) { return magnitude * float3(gradient, magnitude); }(metal::length(gradient));
    output.write(metal::select(float4(0.0F), covered * float4(moment, 1.0F), bool4(covered > 0.0F)), position);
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
    const auto lit = [&](const auto& self, const float3 light, const uint index) -> float3 {
        const float4 shape = highlights.read(uint2(2U * index, 0U));
        const float glow = metal::fast::exp(-metal::distance_squared(point, shape.xy) * shape.z) * shape.w;
        const float3 next = metal::fma(float3(glow), highlights.read(uint2(2U * index + 1U, 0U)).rgb, light);
        return index + 1U < count ? self(self, next, index + 1U) : next;
    };
    const float3 ambient = (parameters.level + metal::max(metal::dot(point + 1.0F, float2(parameters.gradient)) / 2.0F, 0.0F)) * float3(parameters.tint);
    const float3 light = count > 0U ? lit(lit, ambient, 0U) : ambient;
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
    threadgroup metal::atomic_uint local_bins[4U * 256U];
    const float4 color = source.read(grid_position(origin));
    const float4 levels = float4(color.rgb, metal::dot(color.rgb, float3(parameters.luminance)));
    const float4 positive = metal::max(levels, 0.0F);
    const float4 logarithmic = metal::log2(metal::max(positive, parameters.floor)) - metal::log2(parameters.reference);
    const float4 stops = logarithmic - parameters.origin + parameters.linear_span * (metal::min(positive, parameters.floor) / parameters.floor);
    const uint stride = parameters.bins;
    const uint lanes = size.x * size.y;
    const bool4 counted = bool4(color.a > 0.0F) && !metal::isnan(levels);
    const uint4 slots = uint4(0U, 1U, 2U, 3U) * stride + uint4(metal::select(float4(0.0F), metal::clamp(stops * parameters.bins_per_stop, 0.0F, float(stride - 1U)), counted));
    const uint active = metal::simd_sum(1U);
    const auto accumulated = [&](const auto histogram) {
        const auto tallied = [&](const uint plane) {
            const uint slot = slots[plane];
            const uint first = metal::simd_broadcast_first(slot);
            const bool uniform = metal::simd_all(counted[plane] && slot == first);
            const uint count = uniform ? (metal::simd_is_first() ? active : 0U) : uint(counted[plane]);
            return count != 0U ? metal::atomic_fetch_add_explicit(&histogram[slot], count, metal::memory_order_relaxed) : 0U;
        };
        [&](const auto... plane) { (tallied(plane), ...); }(0U, 1U, 2U, 3U);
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
    stride <= 256U ? gathered() : accumulated(bins);
}

template <typename Channel>
[[kernel]] void histogram_counts(metal::texture2d<Channel, metal::access::write> output [[texture(0)]], constant metal_grid_origin& origin [[buffer(1)]], const device uint* bins [[buffer(2)]]) {
    const uint2 position = grid_position(origin);
    const uint4 slots = uint4(0U, 1U, 2U, 3U) * output.get_width() + position.x;
    output.write(metal::vec<Channel, 4>(uint4(bins[slots.x], bins[slots.y], bins[slots.z], bins[slots.w])), position);
}

INSTANTIATE_KERNEL("histogram_counts", histogram_counts, float);
INSTANTIATE_KERNEL("histogram_integer_counts", histogram_counts, uint);

[[kernel]] void waveform(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> source [[texture(1)]], constant Waveform_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 color = source.read(position);
    const float4 levels = present(float4(color.rgb, metal::dot(color.rgb, float3(parameters.luminance))), color.a > 0.0F);
    const float column = float(position.x * uint(parameters.width) / source.get_width());
    const float4 rows = metal::clamp(metal::floor(levels * float(parameters.height)), 0.0F, float(parameters.height - 1));
    output.write(metal::select(rows * float(parameters.width) + column, float4(-1.0F), metal::isnan(levels)), position);
}

[[kernel]] void vectorscope(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    constant Vectorscope_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 color = source.read(position);
    const float2 chroma = (transform(parameters.to_ypbpr) * float4(color.rgb, 1.0F)).yz;
    output.write(cell((chroma + parameters.reach) / (2.0F * parameters.reach), int2(parameters.width, parameters.height), color.a > 0.0F && parameters.reach > 0.0F), position);
}

[[kernel]] void chromaticity(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    constant Chromaticity_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 color = source.read(position);
    const float3 xyz = (transform(parameters.to_xyz) * float4(color.rgb, 1.0F)).xyz;
    const float total = xyz.x + xyz.y + xyz.z;
    output.write(cell(xyz.xy / total, int2(parameters.width, parameters.height), color.a > 0.0F && total > 0.0F), position);
}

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
        return present ? float4(source.read(uint2(point)).rgb, 1.0F) : float4(0.0F);
    };
    const auto compensated = [](const metal::float2x4 total, const float4 tap) {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
        const float4 value = tap - total[1];
        const float4 next = total[0] + value;
        const bool4 present = bool4(tap.a > 0.0F);
        return metal::float2x4(metal::select(total[0], next, present), metal::select(total[1], (next - total[0]) - value, present));
    };
    const auto summed = [&](const auto& self, const metal::float2x4 total, const uint2 tap) -> metal::float2x4 {
        const uint2 next = metal::select(tap + uint2(1U, 0U), uint2(0U, tap.y + 1U), bool2(tap.x + 1U >= taps.x));
        return tap.y < taps.y ? self(self, compensated(total, tapped(tap)), next) : total;
    };
    const float4 sum = summed(summed, metal::float2x4(0.0F), uint2(0U))[0];
    output.write(float4(sum.rgb / metal::max(sum.a, 1.0F), sum.a), position);
}
