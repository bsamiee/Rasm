using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Graphics.Benchmarks;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks.Passes;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Quantization")]
public class QuantizationBenchmarks : FramePassBenchmarks {
    private static readonly Quantizer s_uint8 = OutputDepth.UInt8.Levels.IfNone(static () => throw new InvalidOperationException("8-bit quantizer missing."));

    [Params(false, true)]
    public bool DiffusesError { get; init; }

    private protected override Pass PassAt(int slot) {
        (Dither dither, int stages) = DiffusesError ? (Dither.FloydSteinberg, 2) : (Dither.BlueNoise, 3);
        return new(new Picture.Quantized(new Picture.Frame(), new QuantizationScheme.Uniform(s_uint8, dither, 1f)), stages);
    }

    private protected override FramePixels Source(int seed)
        => Plates.Hdr(Extent, new PixelContent.Colors(AlphaConvention.Associated), seed,
            static pixel => new Vector4(Vector3.Clamp(pixel.AsVector3() / (Vector3.One + pixel.AsVector3()), Vector3.Zero, Vector3.One), 1f));

    [Benchmark]
    public Unit Quantize() => SubmitNextFrame();

    private protected override void RequireResult(Vector4[] source, Vector4[] pixels) {
        float maxCode = s_uint8.MaxCode;
        float lift = DiffusesError ? 0.5f : 1f;
        DigestValidator.Require(nameof(Quantize), pixels.All(static pixel => pixel.W is 1f)
            && Enumerable.Range(0, 3).All(lane => Enumerable.Range(0, source.Length).All(index => {
                float channel = pixels[index][lane];
                float code = float.Round(channel * maxCode, MidpointRounding.ToEven);
                return channel is >= 0f and <= 1f && (channel == code / maxCode || channel == code * (1f / maxCode))
                    && float.Abs(code - source[index][lane] * maxCode) <= lift + 0.5f;
            }) && Enumerable.Range(0, source.Length).Any(index =>
                float.Round(pixels[index][lane] * maxCode, MidpointRounding.ToEven) != float.Round(source[index][lane] * maxCode, MidpointRounding.AwayFromZero))));
    }
}
