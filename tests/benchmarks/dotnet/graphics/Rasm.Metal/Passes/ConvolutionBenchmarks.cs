using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Imaging;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks.Passes;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Convolution")]
public class ConvolutionBenchmarks : FramePassBenchmarks {
    [Params(15, 33)]
    public int Side { get; init; }

    private protected override Pass PassAt(int slot) {
        PixelExtent spread = PixelExtent.Validated(Side, Side).ThrowIfFail();
        int area = Side * Side;
        return Side is 33
            ? new(new Picture.Convolved(new Picture.Frame(), Picture.Of(new PixelFrame(default, spread, spread, new PixelContent.Values(), static block => block.Fill(1f))), WrapMode.Clamp), 3)
            : new(new Picture.Filtered(new Picture.Frame(), new ImageFilter.Correlation(Side, Side, [.. Enumerable.Repeat(1f / area, area)], WrapMode.Clamp)), 2);
    }

    [Benchmark]
    public Unit Convolve() => SubmitNextFrame();

    private protected override void RequireResult(Vector4[] source, Vector4[] pixels) {
        (int X, int Y)[] probes = [.. from y in new[] { 0, Extent.Height / 2, Extent.Height - 1 }
                                   from x in new[] { 0, Extent.Width / 2, Extent.Width - 1 }
                                   select (x, y)];
        Vector4[] expected = Means(Side);
        double error = SquaredDistance([.. probes.Select(at => pixels[at.Y * Extent.Width + at.X])]);
        DigestValidator.Require(nameof(Convolve), 4d * error < double.Min(SquaredDistance(Means(Side - 2)), SquaredDistance(Means(Side + 2))));

        double SquaredDistance(Vector4[] values) => expected.Zip(values, static (a, b) => (double)Vector4.DistanceSquared(a, b)).Sum();

        Vector4[] Means(int width)
            => [.. from at in probes
                   let samples = from dy in Enumerable.Range(-width / 2, width)
                                 from dx in Enumerable.Range(-width / 2, width)
                                 select source[int.Clamp(at.Y + dy, 0, Extent.Height - 1) * Extent.Width + int.Clamp(at.X + dx, 0, Extent.Width - 1)]
                   select samples.Aggregate(Vector4.Zero, static (sum, value) => sum + value) / (width * width)];
    }
}
