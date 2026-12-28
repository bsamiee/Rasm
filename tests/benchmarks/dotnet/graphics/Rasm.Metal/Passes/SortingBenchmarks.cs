using System.Collections.Generic;
using System.Numerics;
using BenchmarkDotNet.Attributes;
using Metal;
using Rasm.Benchmarking;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using Rasm.Metal.Frames;

namespace Rasm.Metal.Benchmarks.Passes;

// --- [FIXTURES] ------------------------------------------------------------------------

public enum SortingRegime {
    HorizontalSpans,
    TailQuantiles,
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Sorting")]
public class SortingBenchmarks : FramePassBenchmarks {
    private static readonly PixelExtent s_bounds = PixelExtent.Validated(2, 1).ThrowIfFail();

    [ParamsAllValues]
    public SortingRegime Regime { get; init; }

    private protected override PixelExtent Output
        => Regime switch {
            SortingRegime.HorizontalSpans => Extent,
            SortingRegime.TailQuantiles => s_bounds,
        };

    private protected override int ExpectedStages
        => Regime switch {
            SortingRegime.HorizontalSpans => 2,
            SortingRegime.TailQuantiles => 3,
        };

    private protected override Picture PassAt(int slot)
        => Regime switch {
            SortingRegime.HorizontalSpans => Spans(SortDirection.Right),
            SortingRegime.TailQuantiles => new Picture.Measured(new Picture.Frame(), new Measurement.Percentiles(0.00005f, 0.99995f, Gamut.Acescg)),
        };

    [Benchmark]
    public MTLCommandBufferStatus Sort() => SubmitNextFrame();

    private static Picture Spans(SortDirection direction) => direction.Sorted(new Picture.Frame(), SortMetric.Luma, GradingStyle.Linear, Gamut.Acescg, 0f, 1f);

    private protected override void RequireResult(FrameTextures frame, Vector4[] pixels)
        => DigestValidator.Require(nameof(Sort), Regime switch {
            SortingRegime.HorizontalSpans => SpansConserved(frame, pixels, SortDirection.Right),
            SortingRegime.TailQuantiles => QuantilesMatched(frame, pixels, 0.00005f, 0.99995f),
        });

    private static double Luminance(Vector4 pixel) {
        Vector3 weights = Gamut.Acescg.Luminance;
        return ((double)pixel.X * weights.X + (double)pixel.Y * weights.Y + (double)pixel.Z * weights.Z) / pixel.W;
    }

    private static double Rounding(Vector4 pixel) {
        double operations = 4d * (float.BitIncrement(1f) - 1d) / 2d;
        return Luminance(Vector4.Abs(pixel)) * operations / (1d - operations);
    }

    private bool SpansConserved(FrameTextures frame, Vector4[] pixels, SortDirection direction) {
        Vector4[] source = ReadPixels(frame.Read);
        (int rows, int length, int stride) = direction.Transposed ? (Extent.Width, Extent.Height, Extent.Width) : (Extent.Height, Extent.Width, 1);
        return !source.AsSpan().SequenceEqual(pixels) && Enumerable.Range(0, source.Length).All(index => {
            Vector4 before = source[index];
            Vector4 after = pixels[index];
            bool start = direction.Transposed ? index < stride : index % length is 0;
            Vector4 left = start ? after : pixels[index - stride];
            return Luminance(before) - Rounding(before) > 1d || Luminance(before) + Rounding(before) < 0d
                ? before == after
                : Luminance(left) + Rounding(left) > 1d || Luminance(after) < Rounding(after)
                    || Luminance(left) - Rounding(left) <= Luminance(after) + Rounding(after);
        }) && new[] { 0, rows / 2, rows - 1 }.All(row => {
            int start = direction.Transposed ? row : row * length;
            return Ordered(source).SequenceEqual(Ordered(pixels));

            IEnumerable<Vector4> Ordered(Vector4[] plane) => Enumerable.Range(0, length).Select(index => plane[start + index * stride]).OrderBy(static pixel => (pixel.X, pixel.Y, pixel.Z, pixel.W));
        });
    }

    private static bool QuantilesMatched(FrameTextures frame, Vector4[] pixels, float low, float high) {
        Vector4[] source = ReadPixels(frame.Read);
        double[] levels = [.. source.Select(Luminance).Order()];
        double rounding = source.Max(Rounding);
        return Matches(pixels[0], low) && Matches(pixels[1], high);

        bool Matches(Vector4 pixel, float rank)
            => pixel.W == levels.Length && pixel.X == pixel.Y && pixel.X == pixel.Z
                && double.Abs(pixel.X - levels[(int)double.Ceiling(levels.Length * (double)rank) - 1]) <= rounding;
    }
}
