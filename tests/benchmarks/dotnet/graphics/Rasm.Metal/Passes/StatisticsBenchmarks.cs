using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Testing;

namespace Rasm.Metal.Benchmarks.Passes;

[BenchmarkCategory("Histogram")]
public class StatisticsBenchmarks : FramePassBenchmarks {
    private static readonly Scope.Histogram s_histogram = Scope.Histogram.Validated(binsPerStop: 16, topStop: 8, Gamut.Acescg).ThrowIfFail();

    [ParamsAllValues]
    public bool Flat { get; init; }

    private protected override PixelExtent Output => PixelExtent.Validated(s_histogram.Bins, 1).ThrowIfFail();

    private protected override PixelPass Pass => new PixelPass.Measured(new PixelPass.Frame(), new Measurement.Scope(s_histogram));

    private protected override FramePixels Source(uint seed)
        => Flat
            ? new PixelFrame(default, Extent, Extent, new PixelContent.Colors(AlphaConvention.Associated),
                PixelSamples.Fill(PixelSamples.Create(Extent.Width, Extent.Height, _ => new Vector4(new Vector3(seed % 2 is 0 ? 0.18f : 0.75f), 1f))))
            : base.Source(seed);

    private protected override void RequireResult(FrameTextures frame, Vector4[] pixels) {
        Vector4 total = pixels.Aggregate(Vector4.Zero, static (sum, bin) => sum + bin);
        DigestValidator.RequireEqual(nameof(RenderFrame), new Vector4(Extent.Width * Extent.Height), total);
        DigestValidator.Require(nameof(Flat), Flat == (pixels.Count(static bin => bin.X > 0f) == 1));
    }
}
