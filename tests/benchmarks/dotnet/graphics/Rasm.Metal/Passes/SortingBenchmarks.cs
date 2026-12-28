using System.Collections.Generic;
using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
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
            SortingRegime.HorizontalSpans => 4,
            SortingRegime.TailQuantiles => 3,
        };

    private protected override Picture PassAt(int slot)
        => Regime switch {
            SortingRegime.HorizontalSpans => new Picture.Sorted(new Picture.Frame(), new SortOrder.Spans(imaging_measure.light, new ColorEncoding(Gamut.Acescg, new Transfer.Linear()), 0f, 1f)),
            SortingRegime.TailQuantiles => new Picture.Measured(new Picture.Frame(), new Measurement.Percentiles(Fraction.Create(0.00005f), Fraction.Create(0.99995f)) { Working = Gamut.Acescg }),
        };

    [Benchmark]
    public Unit Sort() => SubmitNextFrame();

    private protected override void RequireResult(FrameTextures frame, Vector4[] pixels)
        => DigestValidator.Require(nameof(Sort), Regime switch {
            SortingRegime.HorizontalSpans => SpansConserved(frame, pixels),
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

    private bool SpansConserved(FrameTextures frame, Vector4[] pixels) {
        Vector4[] source = ReadPixels(frame.Read);
        return !source.AsSpan().SequenceEqual(pixels) && Enumerable.Range(0, source.Length).All(index => {
            Vector4 before = source[index];
            Vector4 after = pixels[index];
            Vector4 left = index % Extent.Width is 0 ? after : pixels[index - 1];
            return Luminance(before) - Rounding(before) > 1d || Luminance(before) + Rounding(before) < 0d
                ? before == after
                : Luminance(left) + Rounding(left) > 1d || Luminance(after) < Rounding(after)
                    || Luminance(left) - Rounding(left) <= Luminance(after) + Rounding(after);
        }) && new[] { 0, Extent.Height / 2, Extent.Height - 1 }.All(row => {
            return Ordered(source).SequenceEqual(Ordered(pixels));

            IEnumerable<Vector4> Ordered(Vector4[] plane) => plane.Skip(row * Extent.Width).Take(Extent.Width).OrderBy(static pixel => (pixel.X, pixel.Y, pixel.Z, pixel.W));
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
