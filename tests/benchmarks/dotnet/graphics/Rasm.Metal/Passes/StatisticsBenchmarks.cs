using System.Collections.Generic;
using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Frames;
using Rasm.Testing;

namespace Rasm.Metal.Benchmarks.Passes;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Statistics")]
public class StatisticsBenchmarks : FramePassBenchmarks {
    private static readonly HistogramScale s_scale = HistogramScale.Highlights(binsPerStop: 16, topStop: 8).ThrowIfFail();
    private static readonly PixelExtent s_histogramExtent = PixelExtent.Validated(s_scale.Bins, 1).ThrowIfFail();

    [Params(false, true)]
    public bool FlatExposure { get; init; }

    private protected override PixelExtent Output => s_histogramExtent;

    private protected override int ExpectedStages => 3;

    private protected override Picture PassAt(int slot) => new Picture.Measured(new Picture.Frame(), new Measurement.Histogram(s_scale) { Working = Gamut.Acescg });

    private protected override FramePixels Source(int seed) {
        Random random = new(seed);
        return new PixelFrame(default, Extent, Extent, new PixelContent.Colors(AlphaConvention.Associated), FlatExposure
            ? PixelSamples.Fill(Extent.Width, Extent.Height, new Vector4(new Vector3(0.18f + seed % 3 * 0.25f), 1f))
            : PixelSamples.Fill(Extent.Width, Extent.Height, _ => {
                int bin = random.Next(s_scale.Bins);
                float level = (s_scale.LowerBound(bin) + s_scale.LowerBound(bin + 1)) / 2f;
                return new Vector4(level, level / 2f, level / 4f, 1f);
            }));
    }

    [Benchmark]
    public Unit Measure() => SubmitNextFrame();

    private protected override void RequireResult(FrameTextures frame, Vector4[] pixels) {
        Vector4[] source = ReadPixels(frame.Read);
        float[] boundaries = [.. Enumerable.Range(0, s_scale.Bins).Select(s_scale.LowerBound)];
        DigestValidator.Require(nameof(Measure), (from lane in Enumerable.Range(0, 4)
                                                  let counts = (from index in Enumerable.Range(0, source.Length)
                                                                let level = lane is 3 ? Vector3.Dot(source[index].AsVector3(), Gamut.Acescg.Luminance) : source[index][lane]
                                                                select System.Array.BinarySearch(boundaries, level) switch { >= 0 and var found => found, var insertion => int.Max(0, ~insertion - 1) })
                                                      .CountBy(static cell => cell).ToDictionary()
                                                  select Enumerable.Range(0, pixels.Length).All(cell => pixels[cell][lane] == counts.GetValueOrDefault(cell))).All(static held => held));
    }
}
