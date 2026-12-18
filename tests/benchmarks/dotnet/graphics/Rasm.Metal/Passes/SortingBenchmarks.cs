using System.Collections.Generic;
using System.Numerics;
using BenchmarkDotNet.Attributes;
using Metal;
using Rasm.Benchmarking;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks.Passes;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SortingRegime {
    HorizontalSpans,
    VerticalSpans,
    TailQuantiles,
    InteriorQuantiles,
}

// --- [SERVICES] ------------------------------------------------------------------------

[BenchmarkCategory("Sorting")]
public class SortingBenchmarks : FramePassBenchmarks {
    private static readonly PixelExtent s_bounds = PixelExtent.Validated(2, 1).ThrowIfFail();

    [ParamsAllValues]
    public SortingRegime Regime { get; init; }

    private protected override PixelExtent Output => Regime is SortingRegime.TailQuantiles or SortingRegime.InteriorQuantiles ? s_bounds : Extent;

    private protected override Option<int> ExpectedStages
        => Regime switch {
            SortingRegime.HorizontalSpans => 2,
            SortingRegime.VerticalSpans => 4,
            SortingRegime.TailQuantiles or SortingRegime.InteriorQuantiles => 3,
        };

    private protected override PixelPass PassAt(int slot)
        => Regime switch {
            SortingRegime.HorizontalSpans => SortDirection.Right.Sorted(new PixelPass.Frame(), SortMetric.Luma, GradingStyle.Linear, Gamut.Acescg, 0f, 1f),
            SortingRegime.VerticalSpans => SortDirection.Down.Sorted(new PixelPass.Frame(), SortMetric.Luma, GradingStyle.Linear, Gamut.Acescg, 0f, 1f),
            SortingRegime.TailQuantiles => new PixelPass.Measured(new PixelPass.Frame(), new Measurement.Percentiles(0.00005f, 0.99995f, Gamut.Acescg)),
            SortingRegime.InteriorQuantiles => new PixelPass.Measured(new PixelPass.Frame(), new Measurement.Percentiles(0.01f, 0.99f, Gamut.Acescg)),
        };

    [Benchmark]
    public MTLCommandBufferStatus Sort() => SubmitNextFrame();

    private protected override void RequireResult(FrameTextures frame, Vector4[] pixels)
        => DigestValidator.Require(nameof(Sort), Regime switch {
            SortingRegime.HorizontalSpans => SpansConserved(frame, pixels, SortDirection.Right),
            SortingRegime.VerticalSpans => SpansConserved(frame, pixels, SortDirection.Down),
            SortingRegime.TailQuantiles => QuantilesMatched(frame, pixels, 0.00005f, 0.99995f),
            SortingRegime.InteriorQuantiles => QuantilesMatched(frame, pixels, 0.01f, 0.99f),
        });

    private bool SpansConserved(FrameTextures frame, Vector4[] pixels, SortDirection direction) {
        Vector4[] source = ReadPixels(frame.Read);
        (int rows, int length, int stride) = direction.Transposed ? (Extent.Width, Extent.Height, Extent.Width) : (Extent.Height, Extent.Width, 1);
        return !source.AsSpan().SequenceEqual(pixels) && new[] { 0, rows / 2, rows - 1 }.All(row => {
            int start = direction.Transposed ? row : row * length;
            return Ordered(source).SequenceEqual(Ordered(pixels));

            IEnumerable<Vector4> Ordered(Vector4[] plane)
                => Enumerable.Range(0, length).Select(index => plane[start + index * stride]).OrderBy(static pixel => (pixel.X, pixel.Y, pixel.Z, pixel.W));
        });
    }

    private static bool QuantilesMatched(FrameTextures frame, Vector4[] pixels, float low, float high) {
        Vector4[] source = ReadPixels(frame.Read);
        Vector3 weights = Gamut.Acescg.Luminance;
        float[] levels = [.. source.Select(pixel => Vector3.Dot(weights, pixel.AsVector3() / pixel.W))];
        System.Array.Sort(levels);
        int count = levels.Length;
        float expectedLow = levels[(int)long.Clamp((long)double.Ceiling(count * (double)low) - 1L, 0L, count - 1L)];
        float expectedHigh = levels[(int)long.Clamp((long)double.Ceiling(count * (double)high) - 1L, 0L, count - 1L)];
        return pixels.Length is 2 && pixels[0].W == count && pixels[0].X <= pixels[1].X
            && float.Abs(pixels[0].X - expectedLow) <= 1e-3f && float.Abs(pixels[1].X - expectedHigh) <= 1e-3f;
    }
}
