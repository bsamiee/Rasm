using System.Collections.Generic;
using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;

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

    private protected override Pass PassAt(int slot)
        => Regime switch {
            SortingRegime.HorizontalSpans => new(new Picture.Sorted(new Picture.Frame(), new SortOrder.Spans(PixelMeasure.Light, ColorEncoding.Linear(Gamut.Acescg), 0f, 1f)), 4),
            SortingRegime.TailQuantiles => new(new Picture.Measured(new Picture.Frame(),
                new Measurement.Percentiles(Fraction.Create(0.00005f), Fraction.Create(0.99995f)) { Working = Gamut.Acescg }), 3) { Output = s_bounds },
        };

    [Benchmark]
    public Unit Sort() => SubmitNextFrame();

    private protected override void RequireResult(Vector4[] source, Vector4[] pixels) {
        DigestValidator.Require(nameof(Sort), Regime switch {
            SortingRegime.HorizontalSpans => !source.AsSpan().SequenceEqual(pixels) && Enumerable.Range(0, source.Length).All(InOrder)
                && new[] { 0, Extent.Height / 2, Extent.Height - 1 }.All(row => Ordered(source, row).SequenceEqual(Ordered(pixels, row))),
            SortingRegime.TailQuantiles => QuantilesMatched(),
        });

        bool InOrder(int index) {
            Vector4 before = source[index];
            Vector4 after = pixels[index];
            Vector4 left = index % Extent.Width is 0 ? after : pixels[index - 1];
            double level = Luminance(before);
            double rounding = Rounding(before);
            return level - rounding > 1d || level + rounding < 0d
                ? before == after
                : Luminance(left) + Rounding(left) > 1d || Luminance(after) < Rounding(after)
                    || Luminance(left) - Rounding(left) <= Luminance(after) + Rounding(after);
        }

        static IEnumerable<Vector4> Ordered(Vector4[] plane, int row)
            => plane.Skip(row * Extent.Width).Take(Extent.Width).OrderBy(static pixel => (pixel.X, pixel.Y, pixel.Z, pixel.W));

        bool QuantilesMatched() {
            double[] levels = [.. source.Select(Luminance).Order()];
            double rounding = source.Max(Rounding);
            return Matches(pixels[0], 0.00005f) && Matches(pixels[1], 0.99995f);

            bool Matches(Vector4 pixel, float rank)
                => pixel.W == levels.Length && pixel.X == pixel.Y && pixel.X == pixel.Z
                    && double.Abs(pixel.X - levels[(int)double.Ceiling(levels.Length * (double)rank) - 1]) <= rounding;
        }
    }

    private static double Luminance(Vector4 pixel) {
        Vector3 weights = Gamut.Acescg.Luminance;
        return ((double)pixel.X * weights.X + (double)pixel.Y * weights.Y + (double)pixel.Z * weights.Z) / pixel.W;
    }

    private static double Rounding(Vector4 pixel) {
        double operations = 4d * (float.BitIncrement(1f) - 1d) / 2d;
        return Luminance(Vector4.Abs(pixel)) * operations / (1d - operations);
    }
}
