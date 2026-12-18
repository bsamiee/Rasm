using System.Numerics;
using BenchmarkDotNet.Attributes;
using Metal;
using Rasm.Benchmarking;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Tone;
using Rasm.Testing;

namespace Rasm.Metal.Benchmarks.Passes;

// --- [TYPES] ---------------------------------------------------------------------------

public enum FilterRegime {
    GaussianMps,
    GaussianPyramid,
    BloomPyramid,
    LocalToneSurrounds,
    BokehGather,
}

// --- [SERVICES] ------------------------------------------------------------------------

[BenchmarkCategory("Filters")]
public class FiltersBenchmarks : FramePassBenchmarks {
    [ParamsAllValues]
    public FilterRegime Regime { get; init; }

    private protected override bool Approximate => Regime is FilterRegime.LocalToneSurrounds;

    private protected override int ExpectedStages => Regime is FilterRegime.BokehGather ? 3 : 2;

    private protected override PixelPass PassAt(int slot)
        => Regime switch {
            FilterRegime.GaussianMps => new PixelPass.Filtered(new PixelPass.Frame(), new ImageFilter.Gaussian(4d, WrapMode.Clamp)),
            FilterRegime.GaussianPyramid => new PixelPass.Filtered(new PixelPass.Frame(), new ImageFilter.Gaussian(24d, WrapMode.Clamp)),
            FilterRegime.BloomPyramid => new PixelPass.Filtered(new PixelPass.Frame(), new ImageFilter.Bloom(6)),
            FilterRegime.LocalToneSurrounds => new PixelPass.Filtered(new PixelPass.Frame(), new ImageFilter.LocalTone(0.75f, 1.15f, 1.1f, 64d, 160d, Gamut.Acescg)),
            FilterRegime.BokehGather => Bokeh.Focal(
                new PixelPass.Frame(), Iris.Create(6, 0d, 0.2d, 0d, 1d), 0.05d, Extent,
                new DistanceField.Box(new Vector2(0.25f, 0.125f), 0.25f), FieldPlacement.Default.Frame(Extent), 0.25f, 2, new VaryingNumber(16f)).ThrowIfFail(),
        };

    private (int Dark, int Bright) Probes => (Extent.Width / 4, 3 * Extent.Width / 4);

    private protected override FramePixels Source(uint seed)
        => Regime switch {
            FilterRegime.GaussianMps or FilterRegime.GaussianPyramid => new PixelFrame(default, Extent, Extent, new PixelContent.Colors(AlphaConvention.Associated),
                PixelSamples.Fill(PixelSamples.Create(Extent.Width, Extent.Height, at => new Vector4(
                    at.X < Extent.Width / 2 ? 0f : 1f, at.Y < Extent.Height / 2 ? 0f : 1f, (float)(at.X + at.Y + seed % 3u) / Extent.Width, 1f)))),
            FilterRegime.LocalToneSurrounds => new PixelFrame(default, Extent, Extent, new PixelContent.Colors(AlphaConvention.Straight),
                PixelSamples.Fill(PixelSamples.Create(Extent.Width, Extent.Height, at => {
                    int stops = 3 + (int)(seed % 3u);
                    bool probe = at.Y == Extent.Height / 2 && (at.X == Probes.Dark || at.X == Probes.Bright);
                    float level = float.ScaleB(Metering.MiddleGray, probe ? 0 : at.X < Extent.Width / 2 ? -stops : stops);
                    return new Vector4(2f * level, level, level / 2f, at.Y % 2 is 0 ? 1f : 0.5f);
                }))),
            FilterRegime.BloomPyramid or FilterRegime.BokehGather => base.Source(seed),
        };

    [Benchmark]
    public MTLCommandBufferStatus Filter() => SubmitNextFrame();

    private protected override void RequireResult(FrameTextures frame, Vector4[] pixels) {
        Vector4[] source = ReadPixels(frame.Read);
        int middle = Extent.Height / 2 * Extent.Width;
        DigestValidator.Require(nameof(Filter), Regime switch {
            FilterRegime.GaussianMps => Step(4),
            FilterRegime.GaussianPyramid => Step(24),
            FilterRegime.LocalToneSurrounds => pixels[middle + Probes.Dark].Y > pixels[middle + Probes.Bright].Y
                && pixels[middle].Y < source[middle].Y && pixels[middle + Extent.Width - 1].Y < source[middle + Extent.Width - 1].Y
                && Enumerable.Range(0, pixels.Length).All(index => {
                    Vector4 color = pixels[index];
                    return color.W == source[index].W && color.Y > 0f && color.X == 2f * color.Y && color.Y == 2f * color.Z;
                }),
            FilterRegime.BloomPyramid or FilterRegime.BokehGather => Roughness(pixels) < Roughness(source),
        });

        bool Step(int sigma) {
            ImmutableArray<double> kernel = Gaussian.Kernel(sigma).ThrowIfFail();
            double tail = kernel.Take(kernel.Length / 2 - sigma).Sum();
            int center = middle + Extent.Width / 2;
            return Crosses(1, 0) && Crosses(Extent.Width, 1);

            bool Crosses(int stride, int lane)
                => pixels[center - (sigma + sigma / 2) * stride][lane] < tail && pixels[center - sigma / 2 * stride][lane] > tail
                    && pixels[center + sigma / 2 * stride][lane] < 1d - tail && pixels[center + (sigma + sigma / 2) * stride][lane] > 1d - tail;
        }
    }

    private double Roughness(Vector4[] plane)
        => Enumerable.Range(0, plane.Length).Where(index => (index + 1) % Extent.Width is not 0)
            .Sum(index => (double)Vector3.DistanceSquared(plane[index].AsVector3(), plane[index + 1].AsVector3()));
}
