using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Benchmarking;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Testing;

namespace Rasm.Graphics.Benchmarks;

// --- [TYPES] ---------------------------------------------------------------------------

public enum PictureSize {
    Proxy480,
    FullHd,
    Delivery4K,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Plates {
    internal const string Beauty = nameof(Beauty);

    private static readonly PixelExtent s_proxy480 = PixelExtent.Validated(854, 480).ThrowIfFail();
    private static readonly PixelExtent s_delivery4K = PixelExtent.Validated(PixelExtent.Reference.Width * 2, PixelExtent.Reference.Height * 2).ThrowIfFail();
    private static readonly Lazy<ImmutableArray<Func<Guid, float, Effect>>> s_scene = new(static () => [
        Graded<SceneExposure>(static (state, delta) => state with { Stops = delta }),
        Graded<PrimaryGrade>(static (state, delta) => state with { Contrast = state.Contrast + delta, Pivot = 0.1f, Vibrance = 0.12f, Saturation = 1.04f }),
        Graded<ToneZones>(static (state, delta) => state with { Zones = state.Zones with { SContrast = state.Zones.SContrast + delta } }),
        Graded<ColorDecisionList>(static (state, delta) => state with {
            Correction = state.Correction with { Slope = state.Correction.Slope + new Vector3(delta, 0f, -delta), Offset = new(0.01f), Power = new(1.02f), Saturation = 1.03f },
        }),
        Graded<GlareScene>(static (state, delta) => state with { Causes = [new GlareCause { Kind = new GlareHalo { Share = new Vector3(0.08f + delta) } }] }),
        Graded<Sharpen>(static (state, delta) => state with { Sharpness = 0.4f + delta }),
    ]);
    private static readonly Lazy<ImmutableArray<Effect>> s_output = new(static () => [Kind<ImageFormation>().First, Kind<OutputDither>().First]);

    internal static PixelExtent Extent(PictureSize size)
        => size switch {
            PictureSize.Proxy480 => s_proxy480,
            PictureSize.FullHd => PixelExtent.Reference,
            PictureSize.Delivery4K => s_delivery4K,
        };

    internal static PixelFrame Hdr(PixelExtent size, PixelContent.Colors content, uint seed = DeterministicLcg.DefaultSeed, Func<Vector4, Vector4>? map = null,
        Point origin = default, PixelExtent? extent = null) {
        (int width, int height) = (size.Width, size.Height);
        float invW = 1f / int.Max(1, width - 1);
        float invH = 1f / int.Max(1, height - 1);
        bool associate = content.Alpha == AlphaConvention.Associated;
        return new PixelFrame(origin, size, extent ?? size, content, block => _ = new DeterministicLcg(seed).Generate(MemoryMarshal.Cast<float, Vector4>(block), (rng, index) => {
            (int y, int x) = int.DivRem(index, width);
            (float fx, float fy) = (x * invW, y * invH);
            (float jitter, DeterministicLcg next) = rng.NextSingle();
            float specular = x % 37 is 0 && y % 29 is 0 ? 4.5f : 0f;
            Vector4 sample = new(
                fx * 1.4f + jitter * 0.08f + specular,
                fy * 1.1f + float.Sin((fx + fy) * float.Pi) * 0.35f + jitter * 0.06f,
                (1f - fx) * 0.9f + fy * 0.5f + jitter * 0.05f,
                0.25f + 0.75f * ((x + y) % 8 / 7f));
            Vector4 pixel = map?.Invoke(sample) ?? sample;
            return (associate ? new Vector4(pixel.AsVector3() * pixel.W, pixel.W) : pixel, next);
        }));
    }

    internal static Seq<ExrLayer<PixelFrame>> Render(PixelExtent extent, Gamut gamut, Option<Rectangle> guideWindow = default, uint seed = DeterministicLcg.DefaultSeed) {
        (int width, int height) = (extent.Width, extent.Height);
        PixelContent.Colors colors = new(AlphaConvention.Associated, new ColorEncoding(gamut, new Transfer.Linear()));
        Option<(Point Origin, PixelExtent Size)> guides = guideWindow.Map(static window =>
            (window.Location, PixelExtent.Validated(window.Width, window.Height).ThrowIfFail()));
        PixelFrame beauty = new(default, extent, extent, colors, block => _ = new DeterministicLcg(seed).Generate(MemoryMarshal.Cast<float, Vector4>(block), (rng, index) => {
            (int y, int x) = int.DivRem(index, width);
            (float n1, DeterministicLcg drawn) = rng.NextSingle();
            (float n2, DeterministicLcg next) = drawn.NextSingle();
            float noise = (n1 - n2) * 0.75f;
            Vector3 light = x < width / 2 ? new Vector3(1.4f, 2.6f, 3.8f) : new Vector3(6.2f, 2.1f, 1.3f);
            float alpha = y < height / 2 ? 0.5f : 1f;
            return (y == height / 2 && x == width / 2
                ? new Vector4(2f, -0.125f, 0.5f, 0f)
                : new Vector4(alpha * (light + new Vector3(noise, -0.5f * noise, 0.7f * noise)), alpha), next);
        }));
        return [new(Beauty, beauty, ExrChannels.Rgba), .. guides.Match<Seq<ExrLayer<PixelFrame>>>(
            Some: window => [new(nameof(Albedo), Albedo(window.Origin, window.Size), ExrChannels.Rgb),
                new(nameof(Normal), Normal(window.Origin, window.Size), ExrChannels.Xyz)],
            None: static () => [])];

        PixelFrame Albedo(Point origin, PixelExtent size) => new(origin, size, extent, colors, PixelSamples.Fill(size.Width, size.Height, at => new Vector4(
            (origin.X + (long)at.X < width / 2 ? new Vector3(0.28f, 0.62f, 0.84f) : new Vector3(0.86f, 0.27f, 0.36f))
            * (origin.Y + (long)at.Y < height / 2 ? 0.625f : 1f), 1f)));

        PixelFrame Normal(Point origin, PixelExtent size) => new(origin, size, extent, new PixelContent.Values(), PixelSamples.Fill(size.Width, size.Height, at => new Vector4(
            origin.X + (long)at.X < width / 2 ? -0.36f : 0.36f, origin.Y + (long)at.Y < height / 2 ? 0.48f : -0.48f, 0.8f, 1f)));
    }

    internal static EffectChain Look(int stages, uint seed = DeterministicLcg.DefaultSeed) {
        ImmutableArray<Effect> output = s_output.Value;
        ImmutableArray<Func<Guid, float, Effect>> scene = s_scene.Value;
        int sceneCount = stages - output.Length;
        (ImmutableArray<Effect> effects, _) = new DeterministicLcg(seed).Generate(stages, (random, index) => {
            Guid id = new(index + 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
            return index >= sceneCount
                ? (output[index - sceneCount] with { Id = id }, random)
                : random.NextRange(0.02d, 0.15d) switch { (var gain, var next) => (scene[index % scene.Length](id, (float)gain), next) };
        });

        return EffectChain.Validated(toSeq(effects)).ThrowIfFail();
    }

    private static EffectKind<T> Kind<T>() where T : class, IEffect<T> => EffectCatalog.Standard.Kinds.OfType<EffectKind<T>>().First();

    private static Func<Guid, float, Effect> Graded<T>(Func<T, float, T> tune) where T : class, IEffect<T> {
        Effect<T> template = Kind<T>().First;
        return (id, gain) => template with { Id = id, State = tune(template.State, gain) };
    }

    internal static ulong Digest(string label, ReadOnlySpan<Vector4> pixels) {
        DigestValidator.Require($"{label} pixel count", !pixels.IsEmpty);
        DigestValidator.Require($"{label} finite channels", !MemoryMarshal.Cast<Vector4, float>(pixels).ContainsAnyExceptInRange(float.MinValue, float.MaxValue));
        DigestValidator.Require($"{label} pixel variation", pixels.Length is 1 || pixels.ContainsAnyExcept(pixels[0]));
        return DigestValidator.HashSpan(pixels);
    }
}
