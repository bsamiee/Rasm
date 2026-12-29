using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Warping;
using Rasm.Metal.Frames;

namespace Rasm.Metal.Benchmarks.Passes;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Warp")]
public class WarpBenchmarks : FramePassBenchmarks {
    private const float Swing = 0.02f;

    [Params(4, 16)]
    public int Moments { get; init; }

    private protected override int ExpectedStages => 2;

    private protected override Picture PassAt(int slot) {
        Vector2 middle = 0.5f * new Vector2(Extent.Width, Extent.Height);
        return new Picture.Frame().Through(Warp.Exposed(Shutter.Instant, Moments, (share, _) => [new WarpMap.Homography(Matrix3x2.CreateRotation(Swing * (float)share, middle))]));
    }

    [Benchmark]
    public Unit Exposed() => SubmitNextFrame();

    private protected override void RequireResult(FrameTextures frame, Vector4[] pixels) {
        Vector4[] source = ReadPixels(frame.Read);
        DigestValidator.Require(nameof(Exposed), pixels.All(static pixel => float.IsFinite(Vector4.Dot(pixel, Vector4.One)))
            && source.Zip(pixels).Where(static pair => pair.First != pair.Second).Skip(source.Length / 2).Any()
            && float.Abs(Light(pixels) / Light(source) - 1f) < 0.1f);
    }

    private static float Light(Vector4[] pixels) => pixels.Average(static pixel => Vector3.Dot(pixel.AsVector3(), Vector3.One));
}
