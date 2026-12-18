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
    HistogramSpread,
    HistogramFlat,
    WaveformScatter,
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
            StatisticsRegime.HistogramSpread or StatisticsRegime.HistogramFlat => s_histogramExtent,
            StatisticsRegime.WaveformScatter => s_waveformPlot,
            StatisticsRegime.LuminanceMean => s_texel,
        };

    private protected override Option<int> ExpectedStages => 3;

    private protected override PixelPass PassAt(int slot)
        => new PixelPass.Measured(new PixelPass.Frame(), Regime switch {
            StatisticsRegime.HistogramSpread or StatisticsRegime.HistogramFlat => new Measurement.Scope(s_histogram),
            StatisticsRegime.WaveformScatter => new Measurement.Scope(new Scope.Waveform(s_waveformPlot, Gamut.Acescg)),
            StatisticsRegime.LuminanceMean => new Measurement.Luminance(FrameStatistic.MeanColor, Gamut.Acescg),
        });

    private protected override FramePixels Source(uint seed)
        => Regime is StatisticsRegime.HistogramFlat
            ? new PixelFrame(default, Extent, Extent, new PixelContent.Colors(AlphaConvention.Associated),
                PixelSamples.Fill(PixelSamples.Create(Extent.Width, Extent.Height, _ => new Vector4(new Vector3(0.18f + seed % 3u * 0.25f), 1f))))
            : base.Source(seed);

    [Benchmark]
    public MTLCommandBufferStatus Measure() => SubmitNextFrame();

    private protected override void RequireResult(FrameTextures frame, Vector4[] pixels) {
        Vector4 count = new(Extent.Width * Extent.Height);
        DigestValidator.Require(nameof(Measure), Regime switch {
            StatisticsRegime.HistogramSpread => pixels.Aggregate(Vector4.Zero, static (sum, bin) => sum + bin) == count && pixels.Where(static bin => bin.X > 0f).Skip(1).Any(),
            StatisticsRegime.HistogramFlat => pixels.Aggregate(Vector4.Zero, static (sum, bin) => sum + bin) == count
                && pixels.Where(static bin => bin.X > 0f).Take(2).Count() is 1,
            StatisticsRegime.WaveformScatter => pixels.Length == s_waveformPlot.Width * s_waveformPlot.Height
                && pixels.Aggregate(Vector4.Zero, static (sum, cell) => sum + cell) == count,
            StatisticsRegime.LuminanceMean => MeanMatched(frame, pixels),
        });
    }

    private static bool MeanMatched(FrameTextures frame, Vector4[] pixels) {
        Vector4[] source = ReadPixels(frame.Read);
        double red = source.Sum(static pixel => (double)pixel.X / pixel.W) / source.Length;
        double green = source.Sum(static pixel => (double)pixel.Y / pixel.W) / source.Length;
        double blue = source.Sum(static pixel => (double)pixel.Z / pixel.W) / source.Length;
        Vector3 expected = new((float)red, (float)green, (float)blue);
        return pixels.Length is 1 && pixels[0].W == source.Length && Vector3.Distance(pixels[0].AsVector3(), expected) <= 1e-2f;
    }
}
