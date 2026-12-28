using System.Numerics;
using BenchmarkDotNet.Attributes;
using Metal;
using Rasm.Benchmarking;
using Rasm.Imaging;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Frames;

namespace Rasm.Metal.Benchmarks.Passes;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Convolution")]
public class FourierBenchmarks : FramePassBenchmarks {
    [Params(15, 33)]
    public int Side { get; init; }

    private bool FrequencyDomain => Side is 33;

    private protected override int ExpectedStages => FrequencyDomain ? 3 : 2;

    private protected override Picture PassAt(int slot) {
        PixelExtent spread = PixelExtent.Validated(Side, Side).ThrowIfFail();
        return FrequencyDomain
            ? new Picture.Convolved(new Picture.Frame(),
                Picture.Of(new PixelFrame(default, spread, spread, new PixelContent.Values(), static block => block.Fill(1f))), WrapMode.Clamp)
            : new Picture.Filtered(new Picture.Frame(),
                new ImageFilter.Correlation(Side, Side, [.. Enumerable.Repeat(1f / (Side * Side), Side * Side)], WrapMode.Clamp));
    }

    [Benchmark]
    public MTLCommandBufferStatus Convolve() => SubmitNextFrame();

    private protected override void RequireResult(FrameTextures frame, Vector4[] pixels) {
        Vector4[] source = ReadPixels(frame.Read);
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
