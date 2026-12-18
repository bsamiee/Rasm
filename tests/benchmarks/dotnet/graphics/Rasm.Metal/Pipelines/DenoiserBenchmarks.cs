using System.Numerics;
using BenchmarkDotNet.Attributes;
using Metal;
using Rasm.Benchmarking;
using Rasm.Graphics.Benchmarks;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Testing;

namespace Rasm.Metal.Benchmarks.Pipelines;

// --- [SERVICES] ------------------------------------------------------------------------

[BenchmarkCategory("Denoiser")]
public class DenoiserBenchmarks : FramePassBenchmarks {
    [Params(DenoiseQuality.Fast, DenoiseQuality.High)]
    public DenoiseQuality Quality { get; init; }

    [ParamsAllValues]
    public bool Guided { get; init; }

    private protected override Option<int> ExpectedStages => Guided ? 4 : 2;

    private protected override PixelPass PassAt(int slot)
        => new PixelPass.Denoised(new PixelPass.Frame(), new DenoiseFilter.Beauty(Guided
            ? Some(new DenoiseGuides(new PixelPass.Guide(GuideRole.Albedo), Some<PixelPass>(new PixelPass.Guide(GuideRole.Normal)), Clean: true))
            : None), Quality);

    private protected override FramePixels Source(uint seed) {
        RenderPlates render = Plates.Render(Extent, seed);
        return new FramePixels(Extent) {
            Frame = new PixelFrame(default, Extent, Extent, new PixelContent.Colors(AlphaConvention.Associated), PixelSamples.Fill(render.Beauty.AsMemory())),
            Guides = Guided ? HashMap((GuideRole.Albedo, Guide(render.Albedo)), (GuideRole.Normal, Guide(render.Normal))) : default,
        };

        PixelFrame Guide(ImmutableArray<Vector4> values) => new(default, Extent, Extent, new PixelContent.Values(), PixelSamples.Fill(values.AsMemory()));
    }

    [Benchmark]
    public MTLCommandBufferStatus Denoise() => SubmitNextFrame();

    private protected override void RequireResult(FrameTextures frame, Vector4[] pixels) {
        Vector4[] noisy = ReadPixels(frame.Read);
        int patch = int.Min(128, Extent.ShortSide / 4);
        int half = patch / 2;
        DigestValidator.Require(nameof(Denoise), pixels[0].X < pixels[^1].X && Variance(pixels) < Variance(noisy));

        double Variance(Vector4[] plane) {
            double[] reds = [.. from y in Enumerable.Range(Extent.Height / 2 - half, patch)
                                from x in Enumerable.Range(Extent.Width / 4 - half, patch)
                                select (double)plane[y * Extent.Width + x].X];
            double mean = reds.Average();
            return reds.Average(red => (red - mean) * (red - mean));
        }
    }
}
