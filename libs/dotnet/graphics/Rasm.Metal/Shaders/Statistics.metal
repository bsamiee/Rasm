#include <Blend.h>
#include <Hash.h>
#include <ShaderTypes.h>
#include <Statistics.h>

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

// --- [SAMPLES]

auto inside(const SampleRegion region, const uint2 position) -> bool {
    const int2 at = int2(position);
    return at.x >= region.Left && at.x < region.Right && at.y >= region.Top && at.y < region.Bottom;
}

auto sampled(const float4 texel, const uint32_t stored) -> float4 { return stored != 0 ? unassociated(texel) : texel; }

auto placed(const uint2 position, const uint2 extent) -> float2 { return float2(2.0F, -2.0F) * (float2(position) + 0.5F) / float2(extent) + float2(-1.0F, 1.0F); }

// --- [REDUCTIONS]

auto reduced(const Reduction reduction, const metal::texture2d<float, metal::access::read> values) -> float4 {
    switch (reduction) {
    case ReductionMean: {
        const float4 sums = values.read(uint2(0, 0));
        return sums.a > 0.0F ? float4(sums.rgb / sums.a, sums.a) : float4(0.0F);
    }
    case ReductionMinimum:
        return float4(values.read(uint2(0, 0)).rgb, values.read(uint2(1, 0)).a);
    case ReductionMaximum:
        return values.read(uint2(1, 0));
    }
}

// --- [SCOPES]

auto cell(const float2 place, const int2 plot) -> float {
    const float2 at = metal::floor(place * float2(plot));
    return metal::all(at >= 0.0F) && metal::all(at < float2(plot)) ? at.y * float(plot.x) + at.x : -1.0F;
}

auto count(const metal::texture2d<float, metal::access::read> bins, const uint bin, const uint channel) -> float {
    return metal::dot(metal::round(bins.read(uint2(bin, channel)) * 255.0F), float4(1.0F, 256.0F, 65536.0F, 16777216.0F));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void luminance_samples(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                  metal::texture2d<float, metal::access::read> source [[texture(1)]],
                                  constant LuminanceSamples& parameters [[buffer(0)]],
                                  const uint2 position [[thread_position_in_grid]]) {
    const float4 color = sampled(source.read(position), parameters.Stored);
    const float level = parameters.Greatest != 0 ? metal::max3(color.r, color.g, color.b) : metal::dot(color.rgb, float3(parameters.Weights));
    const float measured = parameters.Logarithmic != 0 ? metal::log2(metal::max(level, parameters.Floor)) : level;
    output.write(inside(parameters.Region, position) && color.a > 0.0F && metal::isfinite(level) ? float4(float3(measured), 1.0F) : float4(float3(parameters.Uncovered), 0.0F), position);
}

[[kernel]] void color_samples(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                              metal::texture2d<float, metal::access::read> source [[texture(1)]],
                              constant ColorSamples& parameters [[buffer(0)]],
                              const uint2 position [[thread_position_in_grid]]) {
    const float4 color = sampled(source.read(position), parameters.Stored);
    output.write(inside(parameters.Region, position) && color.a > 0.0F && metal::all(metal::isfinite(color)) ? float4(color.rgb, 1.0F) : float4(0.0F), position);
}

[[kernel]] void statistic_texel(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                metal::texture2d<float, metal::access::read> values [[texture(1)]],
                                constant StatisticTexel& parameters [[buffer(0)]],
                                const uint2 position [[thread_position_in_grid]]) {
    output.write(reduced(parameters.Reduced, values), position);
}

[[kernel]] void texture_digest(const metal::texture2d<float, metal::access::read> source [[texture(0)]],
                               device metal::atomic_uint* digest [[buffer(0)]],
                               const uint2 position [[thread_position_in_grid]],
                               const uint index [[thread_index_in_threadgroup]]) {
    threadgroup metal::atomic_uint sums[4];
    if (index == 0U) {
        for (uint lane = 0; lane < 4U; ++lane) {
            metal::atomic_store_explicit(&sums[lane], 0U, metal::memory_order_relaxed);
        }
    }
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const uint4 place = pcg4d(uint4(position, source.get_width(), source.get_height()));
    const uint4 sum = metal::simd_sum(pcg4d(as_type<uint4>(source.read(position)) ^ place));
    if (metal::simd_is_first()) {
        for (uint lane = 0; lane < 4U; ++lane) {
            metal::atomic_fetch_add_explicit(&sums[lane], sum[lane], metal::memory_order_relaxed);
        }
    }
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    if (index == 0U) {
        for (uint lane = 0; lane < 4U; ++lane) {
            metal::atomic_fetch_add_explicit(&digest[lane], metal::atomic_load_explicit(&sums[lane], metal::memory_order_relaxed), metal::memory_order_relaxed);
        }
    }
}

[[kernel]] void metering_samples(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                 metal::texture2d<float, metal::access::read> levels [[texture(1)]],
                                 metal::texture2d<float, metal::access::read> bounds [[texture(2)]],
                                 constant MeteringSamples& parameters [[buffer(0)]],
                                 const uint2 position [[thread_position_in_grid]]) {
    const float4 level = levels.read(position);
    const bool kept = level.a > 0.0F && level.x >= bounds.read(uint2(0, 0)).x && level.x <= bounds.read(uint2(1, 0)).x;
    const float weight = kept ? (inside(parameters.Center, position) ? 1.0F : parameters.Border) : 0.0F;
    output.write(float4(float3(metal::log2(metal::max(level.x, parameters.Floor)) * weight), weight), position);
}

[[kernel]] void clipping_samples(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                 metal::texture2d<float, metal::access::read> source [[texture(1)]],
                                 constant ClippingSamples& parameters [[buffer(0)]],
                                 const uint2 position [[thread_position_in_grid]]) {
    const float4 color = source.read(position);
    const bool3 hit = parameters.Above != 0 ? color.rgb >= parameters.Level : color.rgb < parameters.Level;
    output.write(color.a > 0.0F ? float4(metal::select(float3(0.0F), float3(1.0F), hit), 1.0F) : float4(0.0F), position);
}

[[kernel]] void palette_labels(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                               metal::texture2d<float, metal::access::read> colors [[texture(1)]],
                               metal::texture2d<float, metal::access::read> means [[texture(2)]],
                               constant GridOrigin& origin [[buffer(1)]],
                               const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float4 color = colors.read(position);
    float nearest = INFINITY;
    float label = -1.0F;
    for (uint entry = 0; entry < means.get_width(); ++entry) {
        const float4 mean = means.read(uint2(entry, 0));
        const float distance = metal::distance_squared(color.rgb, mean.rgb);
        label = mean.a > 0.0F && distance < nearest ? float(entry) : label;
        nearest = mean.a > 0.0F && distance < nearest ? distance : nearest;
    }
    output.write(color.a > 0.0F && label >= 0.0F ? float4(label, (float2(position) + 0.5F) / float2(output.get_width(), output.get_height()), 1.0F) : float4(-1.0F, 0.0F, 0.0F, 0.0F), position);
}

[[kernel]] void lighting_levels(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                metal::texture2d<float, metal::access::read> sample [[texture(1)]],
                                constant LightingLevels& parameters [[buffer(0)]],
                                const uint2 position [[thread_position_in_grid]]) {
    const float4 color = sample.read(position);
    const float level = metal::max(metal::dot(color.rgb, float3(parameters.Weights)), parameters.Floor);
    const float covered = color.a > 0.0F ? 1.0F : 0.0F;
    output.write(float4(level * covered, level, 0.0F, covered), position);
}

[[kernel]] void lighting_gradients(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                   metal::texture2d<float, metal::access::read> levels [[texture(1)]],
                                   metal::texture2d<float, metal::access::read> across [[texture(2)]],
                                   metal::texture2d<float, metal::access::read> down [[texture(3)]],
                                   constant LightingGradients& parameters [[buffer(0)]],
                                   const uint2 position [[thread_position_in_grid]]) {
    const float covered = levels.read(position).a;
    const float2 gradient = float2(across.read(position).y, down.read(position).y);
    const float magnitude = metal::length(gradient);
    output.write(parameters.Steepest != 0 ? float4(float3(covered * metal::max(metal::abs(gradient.x), metal::abs(gradient.y))), covered)
                                          : covered * float4(magnitude * gradient, magnitude * magnitude, 1.0F),
                 position);
}

[[kernel]] void lighting_band(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                              metal::texture2d<float, metal::access::read> sample [[texture(1)]],
                              metal::texture2d<float, metal::access::read> levels [[texture(2)]],
                              metal::texture2d<float, metal::access::read> ranks [[texture(3)]],
                              constant LightingBand& parameters [[buffer(0)]],
                              const uint2 position [[thread_position_in_grid]]) {
    const float4 level = levels.read(position);
    const float bottom = metal::max(ranks.read(uint2(int2(parameters.Low, 0))).x, parameters.Floor);
    const float top = metal::max(ranks.read(uint2(int2(parameters.High, 0))).x, parameters.Floor);
    const bool banded = level.a > 0.0F && level.y >= bottom && level.y <= top;
    const float weight = banded ? (parameters.Lifted != 0 ? level.y - bottom : 1.0F) : 0.0F;
    output.write(parameters.Placed != 0 ? float4(placed(position, uint2(output.get_width(), output.get_height())) * weight, 0.0F, weight) : float4(sample.read(position).rgb * weight, weight),
                 position);
}

[[kernel]] void histogram(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                          metal::texture2d<float, metal::access::read> source [[texture(1)]],
                          constant HistogramParameters& parameters [[buffer(0)]],
                          const uint2 position [[thread_position_in_grid]]) {
    const float4 color = source.read(position);
    const float4 levels = float4(color.rgb, metal::dot(color.rgb, float3(parameters.Luminance)));
    const float last = float(parameters.BinsPerStop * (parameters.TopStop + 1));
    const float4 mapped = metal::clamp((metal::min(levels, float4(1.0F)) + metal::log2(metal::max(levels, float4(1.0F)))) * float(parameters.BinsPerStop), float4(0.0F), float4(last));
    output.write(color.a > 0.0F ? metal::select(metal::floor(mapped) + 0.5F, float4(-1.0F), metal::isnan(levels)) : float4(-1.0F), position);
}

[[kernel]] void histogram_counts(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                 metal::texture2d<float, metal::access::read> bins [[texture(1)]],
                                 const uint2 position [[thread_position_in_grid]]) {
    output.write(float4(count(bins, position.x, 0), count(bins, position.x, 1), count(bins, position.x, 2), count(bins, position.x, 3)), position);
}

[[kernel]] void waveform(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                         metal::texture2d<float, metal::access::read> source [[texture(1)]],
                         constant WaveformParameters& parameters [[buffer(0)]],
                         const uint2 position [[thread_position_in_grid]]) {
    const float4 color = source.read(position);
    const float4 levels = float4(color.rgb, metal::dot(color.rgb, float3(parameters.Luminance)));
    const float column = float(position.x * uint(parameters.Width) / source.get_width());
    const float4 rows = metal::clamp(metal::floor(levels * float(parameters.Height)), float4(0.0F), float4(float(parameters.Height - 1)));
    output.write(color.a > 0.0F ? metal::select(rows * float(parameters.Width) + column, float4(-1.0F), metal::isnan(levels)) : float4(-1.0F), position);
}

[[kernel]] void vectorscope(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                            metal::texture2d<float, metal::access::read> source [[texture(1)]],
                            constant VectorscopeParameters& parameters [[buffer(0)]],
                            const uint2 position [[thread_position_in_grid]]) {
    const float4 color = source.read(position);
    const float3 ypbpr = (transform(parameters.ToYpbpr) * float4(color.rgb, 1.0F)).xyz;
    output.write(float4(color.a > 0.0F ? cell((ypbpr.yz + parameters.Reach) / (2.0F * parameters.Reach), int2(parameters.Width, parameters.Height)) : -1.0F, 0.0F, 0.0F, 0.0F), position);
}

[[kernel]] void chromaticity(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                             metal::texture2d<float, metal::access::read> source [[texture(1)]],
                             constant ChromaticityParameters& parameters [[buffer(0)]],
                             const uint2 position [[thread_position_in_grid]]) {
    const float4 color = source.read(position);
    const float3 xyz = (transform(parameters.ToXyz) * float4(color.rgb, 1.0F)).xyz;
    const float total = xyz.x + xyz.y + xyz.z;
    output.write(float4(color.a > 0.0F && total > 0.0F ? cell(xyz.xy / total, int2(parameters.Width, parameters.Height)) : -1.0F, 0.0F, 0.0F, 0.0F), position);
}

[[kernel]] void chart_patches(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                              metal::texture2d<float, metal::access::read> source [[texture(1)]],
                              constant ChartPatches& parameters [[buffer(0)]],
                              const uint2 position [[thread_position_in_grid]]) {
    const uint2 grid = uint2(uint(parameters.Columns), output.get_width() / uint(parameters.Columns));
    const float2 center = (float2(position.x % grid.x, position.x / grid.x) + 0.5F) / float2(grid);
    const float2 extent = float2(source.get_width(), source.get_height());
    float3 sum = float3(0.0F);
    float taps = 0.0F;
    for (int row = 0; row < parameters.TapsDown; ++row) {
        for (int column = 0; column < parameters.TapsAcross; ++column) {
            const float2 tap = center + (float2(column, row) + 0.5F - float2(parameters.TapsAcross, parameters.TapsDown) / 2.0F) / float2(parameters.Sides);
            const float4 mapped = transform(parameters.Homography) * float4(tap, 0.0F, 1.0F);
            const float2 point = metal::floor(mapped.xy / mapped.w);
            const bool found = metal::all(point >= 0.0F) && metal::all(point < extent);
            sum += found ? source.read(uint2(point)).rgb : float3(0.0F);
            taps += found ? 1.0F : 0.0F;
        }
    }
    output.write(taps > 0.0F ? float4(sum / taps, taps) : float4(0.0F), position);
}
