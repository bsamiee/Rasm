using System.Collections.Generic;
using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks.Passes;

[BenchmarkCategory("Sorting")]
public class SortingBenchmarks : FramePassBenchmarks {
    [ParamsSource(nameof(Directions))]
    public SortDirection Direction { get; init; } = SortDirection.Right;

    public static IEnumerable<SortDirection> Directions => [SortDirection.Right, SortDirection.Down];

    private protected override PixelPass Pass => Direction.Sorted(new PixelPass.Frame(), SortMetric.Luma, GradingStyle.Linear, Gamut.Acescg, 0f, 1f);

    private protected override void RequireResult(FrameTextures frame, Vector4[] pixels) {
        Vector4[] source = Pixels(frame.Read);
        (int rows, int length, int stride) = Direction.Transposed ? (Extent.Width, Extent.Height, Extent.Width) : (Extent.Height, Extent.Width, 1);
        DigestValidator.Require(nameof(RenderFrame), !source.AsSpan().SequenceEqual(pixels) && new[] { 0, rows / 2, rows - 1 }.All(row => {
            int start = Direction.Transposed ? row : row * length;
            return Ordered(source).SequenceEqual(Ordered(pixels));

            IEnumerable<Vector4> Ordered(Vector4[] plane)
                => Enumerable.Range(0, length).Select(index => plane[start + index * stride]).OrderBy(static pixel => (pixel.X, pixel.Y, pixel.Z, pixel.W));
        }));
    }
}
