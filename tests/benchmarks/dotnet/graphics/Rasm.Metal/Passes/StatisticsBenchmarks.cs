using System.Collections.Generic;
using System.Numerics;
using BenchmarkDotNet.Attributes;
using Metal;
using Rasm.Benchmarking;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Testing;

namespace Rasm.Metal.Benchmarks.Passes;

// --- [TYPES] ---------------------------------------------------------------------------

public enum StatisticsRegime {
    HistogramStops,
    HistogramFlat,
    WaveformRamp,
    LuminanceMean,
}

// --- [SERVICES] ------------------------------------------------------------------------

[BenchmarkCategory("Statistics")]
public class StatisticsBenchmarks : FramePassBenchmarks {
    private static readonly Scope.Histogram s_histogram = Scope.Histogram.Validated(binsPerStop: 16, topStop: 8, Gamut.Acescg).ThrowIfFail();
    private static readonly PixelExtent s_histogramExtent = PixelExtent.Validated(s_histogram.Bins, 1).ThrowIfFail();
    private static readonly PixelExtent s_waveformPlot = PixelExtent.Validated(256, 256).ThrowIfFail();
    private static readonly PixelExtent s_texel = PixelExtent.Validated(1, 1).ThrowIfFail();

    [ParamsAllValues]
    public StatisticsRegime Regime { get; init; }

    private protected override PixelExtent Output
        => Regime switch {
            StatisticsRegime.HistogramStops or StatisticsRegime.HistogramFlat => s_histogramExtent,
            StatisticsRegime.WaveformRamp => s_waveformPlot,
            StatisticsRegime.LuminanceMean => s_texel,
        };

    private protected override int ExpectedStages => 3;

    private protected override PixelPass PassAt(int slot)
        => new PixelPass.Measured(new PixelPass.Frame(), Regime switch {
            StatisticsRegime.HistogramStops or StatisticsRegime.HistogramFlat => new Measurement.Scope(s_histogram),
            StatisticsRegime.WaveformRamp => new Measurement.Scope(new Scope.Waveform(s_waveformPlot, Gamut.Acescg)),
            StatisticsRegime.LuminanceMean => new Measurement.Luminance(FrameStatistic.MeanColor, Gamut.Acescg),
        });

    private protected override FramePixels Source(uint seed)
        => Regime switch {
            StatisticsRegime.HistogramFlat => new PixelFrame(default, Extent, Extent, new PixelContent.Colors(AlphaConvention.Associated),
                PixelSamples.Fill(PixelSamples.Create(Extent.Width, Extent.Height, _ => new Vector4(new Vector3(0.18f + seed % 3u * 0.25f), 1f)))),
            StatisticsRegime.HistogramStops or StatisticsRegime.WaveformRamp => new PixelFrame(default, Extent, Extent, new PixelContent.Colors(AlphaConvention.Associated),
                PixelSamples.Fill(new DeterministicLcg(seed).Generate(Extent.Width * Extent.Height, (rng, _) => {
                    bool plot = Regime is StatisticsRegime.WaveformRamp;
                    (double draw, DeterministicLcg next) = rng.NextRange(0, plot ? Output.Height : s_histogram.Bins);
                    int bin = (int)draw;
                    float level = plot ? (bin + 0.5f) / Output.Height : (s_histogram.LowerBound(bin) + s_histogram.LowerBound(bin + 1)) / 2f;
                    return (new Vector4(level, level / 2f, level / 4f, 1f), next);
                }).Items.AsMemory())),
            StatisticsRegime.LuminanceMean => base.Source(seed),
        };

    [Benchmark]
    public MTLCommandBufferStatus Measure() => SubmitNextFrame();

    private protected override void RequireResult(FrameTextures frame, Vector4[] pixels) {
        Vector4[] source = ReadPixels(frame.Read);
        float[] boundaries = [.. Enumerable.Range(0, s_histogram.Bins).Select(s_histogram.LowerBound)];
        DigestValidator.Require(nameof(Measure), Regime is StatisticsRegime.LuminanceMean
            ? pixels[0].W == source.Length && Enumerable.Range(0, 3).All(lane => {
                double expected = source.Sum(pixel => (double)pixel[lane] / pixel.W) / source.Length;
                double magnitude = source.Sum(pixel => double.Abs((double)pixel[lane] / pixel.W)) / source.Length;
                double rounding = (Extent.Width + Extent.Height + 2) * (float.BitIncrement(1f) - 1d) / 2d;
                return double.Abs(pixels[0][lane] - expected) <= magnitude * rounding / (1d - rounding);
            })
            : (from lane in Enumerable.Range(0, 4)
               let counts = (from index in Enumerable.Range(0, source.Length)
                             let level = lane is 3 ? Vector3.Dot(source[index].AsVector3(), Gamut.Acescg.Luminance) : source[index][lane]
                             let row = int.Clamp((int)float.Floor(level * Output.Height), 0, Output.Height - 1)
                             let bin = System.Array.BinarySearch(boundaries, level) switch { >= 0 and var found => found, var insertion => int.Max(0, ~insertion - 1) }
                             select Regime is StatisticsRegime.WaveformRamp ? row * Output.Width + index % Extent.Width * Output.Width / Extent.Width : bin)
                   .CountBy(static cell => cell).ToDictionary()
               select Enumerable.Range(0, pixels.Length).All(cell => pixels[cell][lane] == counts.GetValueOrDefault(cell))).All(static held => held));
    }
}
