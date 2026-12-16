using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks.Passes;

public enum ConvolutionMethod {
    Direct,
    Fourier,
}

[BenchmarkCategory("Convolution")]
public class FourierBenchmarks : FramePassBenchmarks {
    [Params(15, 31, 33)]
    public int Side { get; init; }

    [ParamsAllValues]
    public ConvolutionMethod Method { get; init; }

    private protected override PixelPass Pass {
        get {
            PixelExtent spread = PixelExtent.Validated(Side, Side).ThrowIfFail();
            return Method switch {
                ConvolutionMethod.Direct => new PixelPass.Filtered(new PixelPass.Frame(),
                    new ImageFilter.Convolution(Side, Side, [.. Enumerable.Repeat(1f / (Side * Side), Side * Side)], WrapMode.Clamp)),
                ConvolutionMethod.Fourier => new PixelPass.Convolved(new PixelPass.Frame(),
                    PixelPass.Of(new PixelFrame(default, spread, spread, new PixelContent.Values(), static block => block.Fill(1f))), WrapMode.Clamp),
            };
        }
    }

    private protected override void RequireResult(FrameTextures frame, Vector4[] pixels) {
        Vector4[] source = Pixels(frame.Read);
        int reach = Side / 2;
        DigestValidator.Require(nameof(RenderFrame), (
            from y in new[] { 0, Extent.Height / 2, Extent.Height - 1 }
            from x in new[] { 0, Extent.Width / 2, Extent.Width - 1 }
            let samples = from dy in Enumerable.Range(-reach, Side)
                          from dx in Enumerable.Range(-reach, Side)
                          select source[int.Clamp(y + dy, 0, Extent.Height - 1) * Extent.Width + int.Clamp(x + dx, 0, Extent.Width - 1)]
            let mean = samples.Aggregate(Vector4.Zero, static (sum, value) => sum + value) / (Side * Side)
            select Vector4.Distance(mean, pixels[y * Extent.Width + x])).All(static difference => difference <= 1e-3f));
    }
}
