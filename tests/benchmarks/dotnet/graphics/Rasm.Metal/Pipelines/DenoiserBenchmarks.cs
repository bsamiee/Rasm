using System.Collections.Generic;
using System.Numerics;
using BenchmarkDotNet.Attributes;
using Metal;
using Rasm.Benchmarking;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Metal", "Denoiser")]
public class DenoiserBenchmarks : FramePassBenchmarks {
    private const int Window = 128;

    [ParamsAllValues]
    public Resolution Size { get; init; }

    [ParamsSource(nameof(Qualities))]
    public DenoiseQuality Quality { get; init; } = Qualities().First();

    public static IEnumerable<DenoiseQuality> Qualities() => [DenoiseQuality.Fast, DenoiseQuality.High];

    [GlobalSetup]
    public void Prepare() {
        PixelExtent extent = Size.Extent;
        Start(
            new PixelPass.Denoised(new PixelPass.Frame(), new DenoiseFilter.Beauty(Some(new DenoiseGuides(new PixelPass.Guide(GuideRole.Albedo), Some<PixelPass>(new PixelPass.Guide(GuideRole.Normal)), Clean: true))), Quality),
            Seq(231u, 232u).Map(seed => ProceduralFixtures.CreateNoisyAovSet(extent.Width, extent.Height, seed)).Map(aovs =>
                MetalFixtures.Frame(extent, aovs.Color.AsSpan(), extent, new Dictionary<GuideRole, IMTLTexture> {
                    [GuideRole.Albedo] = MetalFixtures.Texture(extent, aovs.Albedo.AsSpan()),
                    [GuideRole.Normal] = MetalFixtures.Texture(extent, aovs.Normal.AsSpan()),
                }.ToFrozenDictionary())).Strict(),
            Denoised);
    }

    private static bool Denoised(FrameTextures frame, Vector4[] denoised)
        => denoised[0].X > 0.5f && denoised[^1].X > 1f
            && Variance(denoised, (int)frame.Read.Width, (int)frame.Read.Height) < Variance(MetalFixtures.Pixels(frame.Read), (int)frame.Read.Width, (int)frame.Read.Height);

    private static double Variance(Vector4[] pixels, int width, int height) {
        double[] reds = [.. from y in Enumerable.Range(height / 2 - Window / 2, Window) from x in Enumerable.Range(width / 4 - Window / 2, Window) select (double)pixels[y * width + x].X];
        double mean = reds.Average();
        return reds.Average(red => (red - mean) * (red - mean));
    }
}
