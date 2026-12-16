using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Graphics.Benchmarks;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Testing;

namespace Rasm.Metal.Benchmarks.Pipelines;

[BenchmarkCategory("Denoiser")]
public class DenoiserBenchmarks : FramePassBenchmarks {
    [Params(DenoiseQuality.Fast, DenoiseQuality.High)]
    public DenoiseQuality Quality { get; init; }

    [ParamsAllValues]
    public bool Guided { get; init; }

    private protected override PixelPass Pass
        => new PixelPass.Denoised(new PixelPass.Frame(), new DenoiseFilter.Beauty(Guided
            ? Some(new DenoiseGuides(new PixelPass.Guide(GuideRole.Albedo), Some<PixelPass>(new PixelPass.Guide(GuideRole.Normal)), Clean: true))
            : None), Quality);

    private protected override FramePixels Source(uint seed) {
        NoisyAovBuffers render = PlateFixtures.CreateNoisyAovSet(Extent.Width, Extent.Height, seed);
        return new FramePixels(Extent) {
            Frame = new PixelFrame(default, Extent, Extent, new PixelContent.Colors(AlphaConvention.Associated), PixelSamples.Fill(render.Color.AsMemory())),
            Guides = Guided ? HashMap((GuideRole.Albedo, Guide(render.Albedo)), (GuideRole.Normal, Guide(render.Normal))) : default,
        };

        PixelFrame Guide(ImmutableArray<Vector4> values) => new(default, Extent, Extent, new PixelContent.Values(), PixelSamples.Fill(values.AsMemory()));
    }

    private protected override void RequireResult(FrameTextures frame, Vector4[] pixels) {
        Vector4[] noisy = Pixels(frame.Read);
        DigestValidator.Require(nameof(RenderFrame), pixels[0].X < pixels[^1].X && Variance(pixels) < Variance(noisy));

        double Variance(Vector4[] plane) {
            double[] reds = [.. from y in Enumerable.Range(Extent.Height / 2 - 64, 128)
                                from x in Enumerable.Range(Extent.Width / 4 - 64, 128)
                                select (double)plane[y * Extent.Width + x].X];
            double mean = reds.Average();
            return reds.Average(red => (red - mean) * (red - mean));
        }
    }
}
