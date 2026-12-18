using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Benchmarking;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Testing;

namespace Rasm.Graphics.Benchmarks;

// --- [TYPES] ---------------------------------------------------------------------------

public enum PictureSize {
    Proxy480,
    FullHd,
    Delivery4K,
}

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record RenderPlates(PixelExtent Extent, ImmutableArray<Vector4> Beauty, ImmutableArray<Vector4> Albedo, ImmutableArray<Vector4> Normal);

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Plates {
    private static readonly PixelExtent s_proxy480 = PixelExtent.Validated(854, 480).ThrowIfFail();
    private static readonly PixelExtent s_delivery4K = PixelExtent.Validated(3840, 2160).ThrowIfFail();

    internal static PixelExtent Extent(PictureSize size)
        => size switch {
            PictureSize.Proxy480 => s_proxy480,
            PictureSize.FullHd => PixelExtent.Reference,
            PictureSize.Delivery4K => s_delivery4K,
        };

    internal static Vector4[] Hdr(PixelExtent extent, uint seed = DeterministicLcg.DefaultSeed) {
        (int width, int height) = (extent.Width, extent.Height);
        float invW = 1f / float.Max(1, width - 1);
        float invH = 1f / float.Max(1, height - 1);
        return ImmutableCollectionsMarshal.AsArray(new DeterministicLcg(seed).Generate(checked(width * height), (rng, index) => {
            (int x, int y) = (index % width, index / width);
            (float fx, float fy) = (x * invW, y * invH);
            (float jitter, DeterministicLcg next) = rng.NextSingle();
            float specular = x % 37 is 0 && y % 29 is 0 ? 4.5f : 0f;
            return (new Vector4(
                fx * 1.4f + jitter * 0.08f + specular,
                fy * 1.1f + float.Sin((fx + fy) * float.Pi) * 0.35f + jitter * 0.06f,
                (1f - fx) * 0.9f + fy * 0.5f + jitter * 0.05f,
                0.25f + 0.75f * ((x + y) % 8 / 7f)), next);
        }).Items) ?? throw new InvalidOperationException("The generated image has no storage.");
    }

    internal static PixelFrame Frame(PixelExtent extent, PixelContent content, uint seed = DeterministicLcg.DefaultSeed)
        => new(default, extent, extent, content, PixelSamples.Fill(Hdr(extent, seed)));

    internal static RenderPlates Render(PixelExtent extent, uint seed = DeterministicLcg.DefaultSeed) {
        (int width, int height) = (extent.Width, extent.Height);
        (ImmutableArray<(Vector4 Beauty, Vector4 Albedo, Vector4 Normal)> texels, _) = new DeterministicLcg(seed).Generate(checked(width * height), (rng, index) => {
            bool leftHalf = index % width < width / 2;
            (float n1, DeterministicLcg drawn) = rng.NextSingle();
            (float n2, DeterministicLcg next) = drawn.NextSingle();
            float noise = (n1 - n2) * 0.75f;
            Vector3 baseLight = leftHalf ? new Vector3(1.4f, 2.6f, 3.8f) : new Vector3(6.2f, 2.1f, 1.3f);
            return ((
                new Vector4(Vector3.Max(Vector3.Zero, baseLight + new Vector3(noise, -0.5f * noise, 0.7f * noise)), 1f),
                leftHalf ? new Vector4(0.28f, 0.62f, 0.84f, 1f) : new Vector4(0.86f, 0.27f, 0.36f, 1f),
                leftHalf ? new Vector4(0f, 0f, 1f, 1f) : new Vector4(0.6f, 0f, 0.8f, 1f)), next);
        });
        return new RenderPlates(
            extent,
            [.. texels.Select(static texel => texel.Beauty)],
            [.. texels.Select(static texel => texel.Albedo)],
            [.. texels.Select(static texel => texel.Normal)]);
    }

    internal static EffectChain Look(int stages) {
        Seq<EffectKind> kinds = EffectCatalog.Standard.Kinds;
        EffectKind<SceneExposure> exposure = kinds.OfType<EffectKind<SceneExposure>>().Single();
        EffectKind<ContrastGrade> contrast = kinds.OfType<EffectKind<ContrastGrade>>().Single();
        EffectKind<ToneZones> toneZones = kinds.OfType<EffectKind<ToneZones>>().Single();
        EffectKind<ColorDecisionList> decision = kinds.OfType<EffectKind<ColorDecisionList>>().Single();
        EffectKind<Bloom> bloom = kinds.OfType<EffectKind<Bloom>>().Single();
        EffectKind<Sharpen> sharpen = kinds.OfType<EffectKind<Sharpen>>().Single();
        EffectKind<ImageFormation> formation = kinds.OfType<EffectKind<ImageFormation>>().Single();
        EffectKind<OutputDither> dither = kinds.OfType<EffectKind<OutputDither>>().Single();

        (ImmutableArray<Effect> sceneEffects, _) = new DeterministicLcg(DeterministicLcg.DefaultSeed).Generate<Effect>(stages - 2, (random, index) => {
            (double gain, DeterministicLcg next) = random.NextRange(0.02d, 0.15d);
            Guid id = new(index + 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
            float delta = (float)gain;
            Effect effect = (index % 6) switch {
                0 => new Effect<SceneExposure>(id, exposure, new SceneExposure(delta)),
                1 => new Effect<ContrastGrade>(id, contrast, new ContrastGrade(1f + delta, Pivot: 0.1f, Vibrance: 0.12f, Saturation: 1.04f)),
                2 => new Effect<ToneZones>(id, toneZones, new ToneZones(GradingTone.Neutral(GradingStyle.Linear) with { SContrast = 1f + delta })),
                3 => new Effect<ColorDecisionList>(id, decision, ColorDecisionList.Default with {
                    Correction = new ColorTransform.Cdl(CdlStyle.FwdNoClamp, new(1f + delta, 1f, 1f - delta), new(0.01f), new(1.02f), 1.03f),
                }),
                4 => new Effect<Bloom>(id, bloom, Bloom.Default with { Strength = 0.08f + delta }),
                _ => new Effect<Sharpen>(id, sharpen, new Sharpen(0.4f + delta)),
            };
            return (effect, next);
        });

        Seq<Effect> effects = toSeq(sceneEffects)
            .Add(new Effect<ImageFormation>(new(stages - 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0), formation, new ImageFormation(new ToneMapping.AgXView())))
            .Add(new Effect<OutputDither>(new(stages, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0), dither, OutputDither.Default));
        return EffectChain.Validated(effects).ThrowIfFail();
    }

    internal static ulong Digest(string label, ReadOnlySpan<Vector4> pixels) {
        DigestValidator.Require(label, !pixels.IsEmpty && (pixels.Length is 1 || pixels.ContainsAnyExcept(pixels[0])));
        DigestValidator.Require(label, !MemoryMarshal.Cast<Vector4, float>(pixels).ContainsAnyExceptInRange(float.MinValue, float.MaxValue));
        return DigestValidator.RequireNonZeroDigest(label, DigestValidator.HashSpan(pixels));
    }
}
