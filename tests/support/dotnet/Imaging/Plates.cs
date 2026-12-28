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
        Graded<GradingPrimary>(static (_, delta) => new GradingPrimary.Linear {
            Contrast = GradingRgbm.Unit with { Master = 1f + delta }, Pivot = 0.1f, Vibrance = 0.12f, Saturation = 1.04f,
        }),
        Graded<ToneZones>(static (state, delta) => state with { SContrast = state.SContrast + delta }),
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

    internal static PixelFrame Hdr(PixelExtent size, PixelContent.Colors content, int seed = 0, Func<Vector4, Vector4>? map = null,
        Point origin = default, PixelExtent? extent = null) {
        float invW = 1f / int.Max(1, size.Width - 1);
        float invH = 1f / int.Max(1, size.Height - 1);
        bool associate = content.Alpha == AlphaConvention.Associated;
        Random random = new(seed);
        return new PixelFrame(origin, size, extent ?? size, content, PixelSamples.Fill(size.Width, size.Height, at => {
            (float fx, float fy, float jitter) = (at.X * invW, at.Y * invH, random.NextSingle());
            float specular = at.X % 37 is 0 && at.Y % 29 is 0 ? 4.5f : 0f;
            Vector4 sample = new(
                fx * 1.4f + jitter * 0.08f + specular,
                fy * 1.1f + float.Sin((fx + fy) * float.Pi) * 0.35f + jitter * 0.06f,
                (1f - fx) * 0.9f + fy * 0.5f + jitter * 0.05f,
                0.25f + 0.75f * ((at.X + at.Y) % 8 / 7f));
            Vector4 pixel = map?.Invoke(sample) ?? sample;
            return associate ? new Vector4(pixel.AsVector3() * pixel.W, pixel.W) : pixel;
        }));
    }

    internal static Seq<ExrLayer<PixelFrame>> Render(PixelExtent extent, Gamut gamut, Option<Rectangle> guideWindow = default, int seed = 0) {
        (int width, int height) = (extent.Width, extent.Height);
        PixelContent.Colors colors = new(AlphaConvention.Associated, new ColorEncoding(gamut, new Transfer.Linear()));
        Option<(Point Origin, PixelExtent Size)> guides = guideWindow.Map(static window =>
            (window.Location, PixelExtent.Validated(window.Width, window.Height).ThrowIfFail()));
        Random random = new(seed);
        PixelFrame beauty = new(default, extent, extent, colors, PixelSamples.Fill(width, height, at => {
            float noise = (random.NextSingle() - random.NextSingle()) * 0.75f;
            Vector3 light = at.X < width / 2 ? new Vector3(1.4f, 2.6f, 3.8f) : new Vector3(6.2f, 2.1f, 1.3f);
            float alpha = at.Y < height / 2 ? 0.5f : 1f;
            return at.Y == height / 2 && at.X == width / 2
                ? new Vector4(2f, -0.125f, 0.5f, 0f)
                : new Vector4(alpha * (light + new Vector3(noise, -0.5f * noise, 0.7f * noise)), alpha);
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

    internal static EffectChain Look(int stages, int seed = 0) {
        ImmutableArray<Effect> output = s_output.Value;
        ImmutableArray<Func<Guid, float, Effect>> scene = s_scene.Value;
        int sceneCount = stages - output.Length;
        Random random = new(seed);
        return EffectChain.Validated(toSeq(Enumerable.Range(0, stages)).Map(index => {
            Guid id = new(index + 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
            return index < sceneCount ? scene[index % scene.Length](id, float.Lerp(0.02f, 0.15f, random.NextSingle())) : output[index - sceneCount] with { Id = id };
        }).Strict()).ThrowIfFail();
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
