using System.Collections.Generic;
using System.Numerics;
using System.Runtime.InteropServices;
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
}

// --- [SERVICES] ------------------------------------------------------------------------

[BenchmarkCategory("Statistics")]
public class StatisticsBenchmarks : FramePassBenchmarks {
    private static readonly Scope.Histogram s_histogram = Scope.Histogram.Validated(binsPerStop: 16, topStop: 8, Gamut.Acescg).ThrowIfFail();
    private static readonly PixelExtent s_histogramExtent = PixelExtent.Validated(s_histogram.Bins, 1).ThrowIfFail();

    [ParamsAllValues]
    public StatisticsRegime Regime { get; init; }

    private protected override PixelExtent Output => s_histogramExtent;

    private protected override int ExpectedStages => 3;

    private protected override PixelPass PassAt(int slot) => new PixelPass.Measured(new PixelPass.Frame(), new Measurement.Scope(s_histogram));

    private protected override FramePixels Source(uint seed)
        => Regime switch {
            StatisticsRegime.HistogramFlat => new PixelFrame(default, Extent, Extent, new PixelContent.Colors(AlphaConvention.Associated),
                PixelSamples.Fill(Extent.Width, Extent.Height, new Vector4(new Vector3(0.18f + seed % 3u * 0.25f), 1f))),
            StatisticsRegime.HistogramStops => new PixelFrame(default, Extent, Extent, new PixelContent.Colors(AlphaConvention.Associated),
                block => _ = new DeterministicLcg(seed).Generate(MemoryMarshal.Cast<float, Vector4>(block), static (rng, _) => {
                    (double draw, DeterministicLcg next) = rng.NextRange(0, s_histogram.Bins);
                    int bin = (int)draw;
                    float level = (s_histogram.LowerBound(bin) + s_histogram.LowerBound(bin + 1)) / 2f;
                    return (new Vector4(level, level / 2f, level / 4f, 1f), next);
                })),
        };

    [Benchmark]
    public MTLCommandBufferStatus Measure() => SubmitNextFrame();

    private protected override void RequireResult(FrameTextures frame, Vector4[] pixels) {
        Vector4[] source = ReadPixels(frame.Read);
        float[] boundaries = [.. Enumerable.Range(0, s_histogram.Bins).Select(s_histogram.LowerBound)];
        DigestValidator.Require(nameof(Measure), (from lane in Enumerable.Range(0, 4)
                                                  let counts = (from index in Enumerable.Range(0, source.Length)
                                                                let level = lane is 3 ? Vector3.Dot(source[index].AsVector3(), Gamut.Acescg.Luminance) : source[index][lane]
                                                                select System.Array.BinarySearch(boundaries, level) switch { >= 0 and var found => found, var insertion => int.Max(0, ~insertion - 1) })
                                                      .CountBy(static cell => cell).ToDictionary()
                                                  select Enumerable.Range(0, pixels.Length).All(cell => pixels[cell][lane] == counts.GetValueOrDefault(cell))).All(static held => held));
    }
}
