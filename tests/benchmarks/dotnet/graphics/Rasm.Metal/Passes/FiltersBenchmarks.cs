using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Frames;
using Rasm.Testing;

namespace Rasm.Metal.Benchmarks.Passes;

// --- [FIXTURES] ------------------------------------------------------------------------

public enum FilterRegime {
    GaussianPyramid,
    BloomPyramid,
    LocalToneSurrounds,
    Defocused,
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Filters")]
public class FiltersBenchmarks : FramePassBenchmarks {
    [ParamsAllValues]
    public FilterRegime Regime { get; init; }

    private protected override bool Approximate => Regime is FilterRegime.LocalToneSurrounds;

    private protected override int ExpectedStages => Regime is FilterRegime.Defocused ? 3 : 2;

    private protected override Picture PassAt(int slot)
        => Regime switch {
            FilterRegime.GaussianPyramid => new Picture.Filtered(new Picture.Frame(), new ImageFilter.Gaussian(24d, WrapMode.Clamp)),
            FilterRegime.BloomPyramid => new Picture.Filtered(new Picture.Frame(), new ImageFilter.Glare(new GlareCause.Halo(6f / 7f, 128d))),
            FilterRegime.LocalToneSurrounds => new Picture.Filtered(new Picture.Frame(), new ImageFilter.LocalTone([(Extent.Share(1d), 0.1f), (Extent.Share(2d), 0f)], Gamut.Acescg) { Lift = new Vector2(1.5f, -2f) }),
            FilterRegime.Defocused => new Picture.Filtered(new Picture.Frame(), new ImageFilter.Defocused(LensPupil.SevenBlades with { AxialColor = 0.05f }, 16d) {
                Share = Some<Picture>(new Picture.Generated(Extent, new ProceduralField.Focus(
                    DistanceField.Shape.Box(new Vector2(0.25f, 0.125f), 0.25f), FieldPlacement.Default.Frame(Extent), Feather: 0.25f, Power: 2, Cap: 1f))),
            }),
        };

    private (int Dark, int Bright) Probes => (Extent.Width / 4, 3 * Extent.Width / 4);

    private protected override FramePixels Source(uint seed)
        => Regime switch {
            FilterRegime.GaussianPyramid => new PixelFrame(default, Extent, Extent, new PixelContent.Colors(AlphaConvention.Associated),
                PixelSamples.Fill(Extent.Width, Extent.Height, at => new Vector4(
                    at.X < Extent.Width / 2 ? 0f : 1f, at.Y < Extent.Height / 2 ? 0f : 1f, (float)(at.X + at.Y + seed % 3u) / Extent.Width, 1f))),
            FilterRegime.LocalToneSurrounds => new PixelFrame(default, Extent, Extent, new PixelContent.Colors(AlphaConvention.Straight),
                PixelSamples.Fill(Extent.Width, Extent.Height, at => {
                    int stops = 3 + (int)(seed % 3u);
                    bool probe = at.Y == Extent.Height / 2 && (at.X == Probes.Dark || at.X == Probes.Bright);
                    float level = float.ScaleB(Metering.MiddleGray, probe ? 0 : at.X < Extent.Width / 2 ? -stops : stops);
                    return new Vector4(2f * level, level, level / 2f, at.Y % 2 is 0 ? 1f : 0.5f);
                })),
            FilterRegime.BloomPyramid or FilterRegime.Defocused => base.Source(seed),
        };

    [Benchmark]
    public Unit Filter() => SubmitNextFrame();

    private protected override void RequireResult(FrameTextures frame, Vector4[] pixels) {
        Vector4[] source = ReadPixels(frame.Read);
        int middle = Extent.Height / 2 * Extent.Width;
        DigestValidator.Require(nameof(Filter), Regime switch {
            FilterRegime.GaussianPyramid => Step(24),
            FilterRegime.LocalToneSurrounds => pixels[middle].Y * source[middle + Extent.Width - 1].Y > pixels[middle + Extent.Width - 1].Y * source[middle].Y
                && Level(middle, middle + Extent.Width / 2 - 1) && Level(middle + Extent.Width - 1, middle + Extent.Width / 2)
                && Enumerable.Range(0, pixels.Length).All(index => {
                    Vector4 color = pixels[index];
                    return color.W == source[index].W && color.Y > 0f && color.X == 2f * color.Y && color.Y == 2f * color.Z;
                }),
            FilterRegime.BloomPyramid or FilterRegime.Defocused => Roughness(pixels) < Roughness(source),
        });

        bool Level(int far, int beside) => float.Abs(float.Log2(pixels[beside].Y / pixels[far].Y)) < 0.02f;

        bool Step(int sigma) {
            ImmutableArray<double> kernel = ImageFilter.Gaussian.Weights(sigma).ThrowIfFail();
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
