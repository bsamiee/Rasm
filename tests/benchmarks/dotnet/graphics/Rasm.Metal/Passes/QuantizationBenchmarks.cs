using System.Numerics;
using BenchmarkDotNet.Attributes;
using Metal;
using Rasm.Benchmarking;
using Rasm.Graphics.Benchmarks;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Testing;

namespace Rasm.Metal.Benchmarks.Passes;

// --- [TYPES] ---------------------------------------------------------------------------

public enum DitherRegime {
    BlueNoisePoint,
    FloydSteinbergWavefront,
}

// --- [SERVICES] ------------------------------------------------------------------------

[BenchmarkCategory("Quantization")]
public class QuantizationBenchmarks : FramePassBenchmarks {
    private static readonly Quantizer s_uint8 = OutputDepth.UInt8.Levels.IfNone(static () => throw new InvalidOperationException("8-bit quantizer missing."));

    [ParamsAllValues]
    public DitherRegime Regime { get; init; }

    private protected override Option<int> ExpectedStages
        => Regime switch {
            DitherRegime.BlueNoisePoint => 3,
            DitherRegime.FloydSteinbergWavefront => 2,
        };

    private protected override PixelPass PassAt(int slot)
        => new PixelPass.Quantized(new PixelPass.Frame(), new QuantizationScheme.Uniform(s_uint8, Regime switch {
            DitherRegime.BlueNoisePoint => Dither.BlueNoise,
            DitherRegime.FloydSteinbergWavefront => Dither.FloydSteinberg,
        }, 1f));

    private protected override FramePixels Source(uint seed)
        => new PixelFrame(default, Extent, Extent, new PixelContent.Colors(AlphaConvention.Associated), PixelSamples.Fill(Plates.Hdr(Extent, seed)
            .Select(static pixel => new Vector4(Vector3.Clamp(pixel.AsVector3() / (Vector3.One + pixel.AsVector3()), Vector3.Zero, Vector3.One), 1f))
            .ToArray()));

    [Benchmark]
    public MTLCommandBufferStatus Quantize() => SubmitNextFrame();

    private protected override void RequireResult(FrameTextures frame, Vector4[] pixels) {
        Vector4[] source = ReadPixels(frame.Read);
        float maxCode = s_uint8.MaxCode;
        double sourceMean = source.Sum(static pixel => (double)pixel.X) / source.Length;
        double outputMean = pixels.Sum(static pixel => (double)pixel.X) / pixels.Length;
        DigestValidator.Require(nameof(Quantize), !pixels.AsSpan().SequenceEqual(source)
            && double.Abs(outputMean - sourceMean) <= 1e-2d
            && pixels.All(pixel => Quantized(pixel.X, maxCode) && Quantized(pixel.Y, maxCode) && Quantized(pixel.Z, maxCode)));
    }

    private static bool Quantized(float channel, float maxCode) => float.Abs(channel * maxCode - float.Round(channel * maxCode, MidpointRounding.ToEven)) <= 1e-3f;
}
