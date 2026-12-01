#include <Blend.h>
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

auto placed(const uint2 position, const uint2 extent) -> float2 { return float2(2.0f, -2.0f) * (float2(position) + 0.5f) / float2(extent) + float2(-1.0f, 1.0f); }

// --- [REDUCTIONS]

auto reduced(const Reduction reduction, const metal::texture2d<float, metal::access::read> values) -> float4 {
    switch (reduction) {
    case ReductionMean: {
        const float4 sums = values.read(uint2(0, 0));
        return sums.a > 0.0f ? float4(sums.rgb / sums.a, sums.a) : float4(0.0f);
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
    return metal::all(at >= 0.0f) && metal::all(at < float2(plot)) ? at.y * float(plot.x) + at.x : -1.0f;
}

auto count(const metal::texture2d<float, metal::access::read> bins, const uint bin, const uint channel) -> float {
    return metal::dot(metal::round(bins.read(uint2(bin, channel)) * 255.0f), float4(1.0f, 256.0f, 65536.0f, 16777216.0f));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void luminance_samples(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                  metal::texture2d<float, metal::access::read> source [[texture(1)]],
                                  constant LuminanceSamples& terms [[buffer(0)]],
                                  const uint2 position [[thread_position_in_grid]]) {
    const float4 color = sampled(source.read(position), terms.Stored);
    const float level = terms.Greatest != 0 ? metal::max3(color.r, color.g, color.b) : metal::dot(color.rgb, float3(terms.Weights));
    const float measured = terms.Logarithmic != 0 ? metal::log2(metal::max(level, terms.Floor)) : level;
    output.write(inside(terms.Region, position) && color.a > 0.0f && metal::isfinite(level) ? float4(float3(measured), 1.0f) : float4(float3(terms.Uncovered), 0.0f), position);
}

[[kernel]] void color_samples(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                              metal::texture2d<float, metal::access::read> source [[texture(1)]],
                              constant ColorSamples& terms [[buffer(0)]],
                              const uint2 position [[thread_position_in_grid]]) {
    const float4 color = sampled(source.read(position), terms.Stored);
    output.write(inside(terms.Region, position) && color.a > 0.0f && metal::all(metal::isfinite(color)) ? float4(color.rgb, 1.0f) : float4(0.0f), position);
}

[[kernel]] void statistic_texel(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                metal::texture2d<float, metal::access::read> values [[texture(1)]],
                                constant StatisticTexel& terms [[buffer(0)]],
                                const uint2 position [[thread_position_in_grid]]) {
    output.write(reduced(terms.Reduced, values), position);
}

[[kernel]] void metering_samples(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                 metal::texture2d<float, metal::access::read> levels [[texture(1)]],
                                 metal::texture2d<float, metal::access::read> bounds [[texture(2)]],
                                 constant MeteringSamples& terms [[buffer(0)]],
                                 const uint2 position [[thread_position_in_grid]]) {
    const float4 level = levels.read(position);
    const bool kept = level.a > 0.0f && level.x >= bounds.read(uint2(0, 0)).x && level.x <= bounds.read(uint2(1, 0)).x;
    const float weight = kept ? (inside(terms.Center, position) ? 1.0f : terms.Border) : 0.0f;
    output.write(float4(float3(metal::log2(metal::max(level.x, terms.Floor)) * weight), weight), position);
}

[[kernel]] void clipping_samples(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                 metal::texture2d<float, metal::access::read> source [[texture(1)]],
                                 constant ClippingSamples& terms [[buffer(0)]],
                                 const uint2 position [[thread_position_in_grid]]) {
    const float4 color = source.read(position);
    const bool3 hit = terms.Above != 0 ? color.rgb >= terms.Level : color.rgb < terms.Level;
    output.write(color.a > 0.0f ? float4(metal::select(float3(0.0f), float3(1.0f), hit), 1.0f) : float4(0.0f), position);
}

[[kernel]] void palette_labels(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                               metal::texture2d<float, metal::access::read> colors [[texture(1)]],
                               metal::texture2d<float, metal::access::read> means [[texture(2)]],
                               constant GridOrigin& origin [[buffer(1)]],
                               const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float4 color = colors.read(position);
    float nearest = INFINITY;
    float label = -1.0f;
    for (uint entry = 0; entry < means.get_width(); ++entry) {
        const float4 mean = means.read(uint2(entry, 0));
        const float distance = metal::distance_squared(color.rgb, mean.rgb);
        label = mean.a > 0.0f && distance < nearest ? float(entry) : label;
        nearest = mean.a > 0.0f && distance < nearest ? distance : nearest;
    }
    output.write(color.a > 0.0f && label >= 0.0f ? float4(label, (float2(position) + 0.5f) / float2(output.get_width(), output.get_height()), 1.0f) : float4(-1.0f, 0.0f, 0.0f, 0.0f), position);
}

[[kernel]] void lighting_levels(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                metal::texture2d<float, metal::access::read> sample [[texture(1)]],
                                constant LightingLevels& terms [[buffer(0)]],
                                const uint2 position [[thread_position_in_grid]]) {
    const float4 color = sample.read(position);
    const float level = metal::max(metal::dot(color.rgb, float3(terms.Weights)), terms.Floor);
    const float covered = color.a > 0.0f ? 1.0f : 0.0f;
    output.write(float4(level * covered, level, 0.0f, covered), position);
}

[[kernel]] void lighting_gradients(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                   metal::texture2d<float, metal::access::read> levels [[texture(1)]],
                                   metal::texture2d<float, metal::access::read> across [[texture(2)]],
                                   metal::texture2d<float, metal::access::read> down [[texture(3)]],
                                   constant LightingGradients& terms [[buffer(0)]],
                                   const uint2 position [[thread_position_in_grid]]) {
    const float covered = levels.read(position).a;
    const float2 gradient = float2(across.read(position).y, down.read(position).y);
    const float magnitude = metal::length(gradient);
    output.write(terms.Steepest != 0 ? float4(float3(covered * metal::max(metal::abs(gradient.x), metal::abs(gradient.y))), covered)
                                     : covered * float4(magnitude * gradient, magnitude * magnitude, 1.0f),
                 position);
}

[[kernel]] void lighting_band(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                              metal::texture2d<float, metal::access::read> sample [[texture(1)]],
                              metal::texture2d<float, metal::access::read> levels [[texture(2)]],
                              metal::texture2d<float, metal::access::read> ranks [[texture(3)]],
                              constant LightingBand& terms [[buffer(0)]],
                              const uint2 position [[thread_position_in_grid]]) {
    const float4 level = levels.read(position);
    const float bottom = metal::max(ranks.read(uint2(terms.Low, 0)).x, terms.Floor);
    const float top = metal::max(ranks.read(uint2(terms.High, 0)).x, terms.Floor);
    const bool banded = level.a > 0.0f && level.y >= bottom && level.y <= top;
    const float weight = banded ? (terms.Lifted != 0 ? level.y - bottom : 1.0f) : 0.0f;
    output.write(terms.Placed != 0 ? float4(placed(position, uint2(output.get_width(), output.get_height())) * weight, 0.0f, weight) : float4(sample.read(position).rgb * weight, weight), position);
}

[[kernel]] void histogram(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                          metal::texture2d<float, metal::access::read> source [[texture(1)]],
                          constant HistogramTerms& terms [[buffer(0)]],
                          const uint2 position [[thread_position_in_grid]]) {
    const float4 color = source.read(position);
    const float4 levels = float4(color.rgb, metal::dot(color.rgb, float3(terms.Luminance)));
    const float last = float(terms.BinsPerStop * (terms.TopStop + 1));
    const float4 mapped = metal::clamp((metal::min(levels, float4(1.0f)) + metal::log2(metal::max(levels, float4(1.0f)))) * float(terms.BinsPerStop), float4(0.0f), float4(last));
    output.write(color.a > 0.0f ? metal::select(metal::floor(mapped) + 0.5f, float4(-1.0f), metal::isnan(levels)) : float4(-1.0f), position);
}

[[kernel]] void histogram_counts(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                 metal::texture2d<float, metal::access::read> bins [[texture(1)]],
                                 const uint2 position [[thread_position_in_grid]]) {
    output.write(float4(count(bins, position.x, 0), count(bins, position.x, 1), count(bins, position.x, 2), count(bins, position.x, 3)), position);
}

[[kernel]] void waveform(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                         metal::texture2d<float, metal::access::read> source [[texture(1)]],
                         constant WaveformTerms& terms [[buffer(0)]],
                         const uint2 position [[thread_position_in_grid]]) {
    const float4 color = source.read(position);
    const float4 levels = float4(color.rgb, metal::dot(color.rgb, float3(terms.Luminance)));
    const float column = float(position.x * uint(terms.Width) / source.get_width());
    const float4 rows = metal::clamp(metal::floor(levels * float(terms.Height)), float4(0.0f), float4(float(terms.Height - 1)));
    output.write(color.a > 0.0f ? metal::select(rows * float(terms.Width) + column, float4(-1.0f), metal::isnan(levels)) : float4(-1.0f), position);
}

[[kernel]] void vectorscope(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                            metal::texture2d<float, metal::access::read> source [[texture(1)]],
                            constant VectorscopeTerms& terms [[buffer(0)]],
                            const uint2 position [[thread_position_in_grid]]) {
    const float4 color = source.read(position);
    const float3 ypbpr = (transform(terms.ToYpbpr) * float4(color.rgb, 1.0f)).xyz;
    output.write(float4(color.a > 0.0f ? cell((ypbpr.yz + terms.Reach) / (2.0f * terms.Reach), int2(terms.Width, terms.Height)) : -1.0f, 0.0f, 0.0f, 0.0f), position);
}

[[kernel]] void chromaticity(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                             metal::texture2d<float, metal::access::read> source [[texture(1)]],
                             constant ChromaticityTerms& terms [[buffer(0)]],
                             const uint2 position [[thread_position_in_grid]]) {
    const float4 color = source.read(position);
    const float3 xyz = (transform(terms.ToXyz) * float4(color.rgb, 1.0f)).xyz;
    const float total = xyz.x + xyz.y + xyz.z;
    output.write(float4(color.a > 0.0f && total > 0.0f ? cell(xyz.xy / total, int2(terms.Width, terms.Height)) : -1.0f, 0.0f, 0.0f, 0.0f), position);
}

[[kernel]] void chart_patches(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                              metal::texture2d<float, metal::access::read> source [[texture(1)]],
                              constant ChartPatches& terms [[buffer(0)]],
                              const uint2 position [[thread_position_in_grid]]) {
    const uint2 grid = uint2(uint(terms.Columns), output.get_width() / uint(terms.Columns));
    const float2 center = (float2(position.x % grid.x, position.x / grid.x) + 0.5f) / float2(grid);
    const float2 extent = float2(source.get_width(), source.get_height());
    float3 sum = float3(0.0f);
    float taps = 0.0f;
    for (int row = 0; row < terms.TapsDown; ++row) {
        for (int column = 0; column < terms.TapsAcross; ++column) {
            const float2 tap = center + (float2(column, row) + 0.5f - float2(terms.TapsAcross, terms.TapsDown) / 2.0f) / float2(terms.Sides);
            const float4 mapped = transform(terms.Homography) * float4(tap, 0.0f, 1.0f);
            const float2 point = metal::floor(mapped.xy / mapped.w);
            const bool found = metal::all(point >= 0.0f) && metal::all(point < extent);
            sum += found ? source.read(uint2(point)).rgb : float3(0.0f);
            taps += found ? 1.0f : 0.0f;
        }
    }
    output.write(taps > 0.0f ? float4(sum / taps, taps) : float4(0.0f), position);
}
