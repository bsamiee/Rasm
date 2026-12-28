using System.Numerics;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Film;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Skies;
using Rasm.Imaging.Video;
using Rasm.Imaging.Warping;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests.Effects;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class EffectLimitsTests {

    // --- [OFFERS]

    public static TheoryData<EffectKind> Kinds => [.. EffectCatalog.Standard.Kinds];

    [Theory]
    [MemberData(nameof(Kinds), DisableDiscoveryEnumeration = true)]
    public void EveryLookAndPreviewAnEffectOffersDraws(EffectKind kind) {
        PixelExtent extent = PixelExtent.Validated(320, 180).ThrowIfFail();
        EffectContext scene = EffectSamples.Context() with {
            Camera = Some(new Camera(Matrix4x4.Identity, new Projection.Rectilinear(extent, ViewWindow.Centered(1f, extent).ThrowIfFail()), None)),
            Lights = Some(new SceneLights(Some(Vector4.UnitZ), HashMap<Guid, Vector4>())),
            Subject = Some<Picture>(new Picture.Frame()),
            Time = Some(NodaTime.Duration.Zero),
            Guides = toHashMap(PlaneRole.Known.Map(static role => (role, (Picture)new Picture.Guide(role)))),
        };
        Seq<Effect> previews = kind.Around(kind.First, 3);
        Seq<(string Name, Effect Effect)> offered = [
            (nameof(EffectKind.First), kind.First),
            .. kind.Looks.Map(static look => (look.Key, look.Effect)),
            .. previews.Map(static (effect, index) => ($"preview {index}", effect)),
        ];

        Assert.NotEmpty(previews);
        Assert.Empty(offered.Choose(held => EffectChain.Validated([held.Effect]).ThrowIfFail().Graph(new Picture.Frame(), scene, EffectFiles.Create()).RunSafe()
            .Match<Option<(string, Error)>>(Succ: static _ => None, Fail: error => Some((held.Name, error)))));
    }

    // --- [LIMITS]

    public static TheoryData<IEffect, IEffect> Limits => new() {
        { Coded(100), Coded(101) },
        { CodecStream.Default with { Saves = 0 }, CodecStream.Default with { Saves = -1 } },
        { Posterize.Default with { Levels = 2 }, Posterize.Default with { Levels = 1 } },
        { Posterize.Default with { DitherCell = ShortSideLength.Create(0.01f) }, Posterize.Default with { DitherCell = ShortSideLength.Create(0f) } },
        { Flashed(1f), Flashed(1.01f) },
        { Lit(1000d), Lit(0d) },
        { Growing(1.5f), Growing(1.6f) },
        { Grid.Default with { Cell = ShortSideLength.Create(1e-9f) }, Grid.Default with { Cell = ShortSideLength.Create(1e-10f) } },
        { RadialWarp.Kaleidoscope with { Mirrors = 1 }, RadialWarp.Kaleidoscope with { Mirrors = -1 } },
        { RadialWarp.Kaleidoscope with { Mirrors = 1000 }, RadialWarp.Kaleidoscope with { Mirrors = 1001 } },
        { RadialWarp.Kaleidoscope with { Zoom = -24f }, RadialWarp.Kaleidoscope with { Zoom = -25f } },
        { RadialWarp.Kaleidoscope with { Zoom = 24f }, RadialWarp.Kaleidoscope with { Zoom = float.NaN } },
    };

    [Theory]
    [MemberData(nameof(Limits), DisableDiscoveryEnumeration = true)]
    public void AnEffectDrawsAtItsLimitAndRefusesTheValueBeyondIt(IEffect within, IEffect beyond) {
        static IO<EffectGraph> Drawn(IEffect state) => EffectSamples.Chain(state).Graph(new Picture.Frame(), EffectSamples.Context(), EffectFiles.Create());

        Assert.Single(Drawn(within).Run().Steps);
        _ = Expect.FailedReason(Drawn(beyond).RunSafe(), ImagingReason.Range);
    }

    private static FilmPhotograph Flashed(float share) => FilmPhotograph.Default with { Process = new FilmProcess(FilmProcess.Default.Camera with { Flash = share }) };

    private static CodecStream Coded(int quality) => CodecStream.Default with { Correction = CodecStream.Default.Correction with { Quality = quality } };

    private static Starfield Lit(double kelvins)
        => Starfield.Default with { Spectrum = new Blackbody(UnitsNet.Temperature.FromKelvins(kelvins), UnitsNet.Temperature.FromKelvins(6200d)) };

    private static Flakes Growing(float stops)
        => Flakes.Default with { Elements = new Scatter(ShortSideLength.Create(0.01f), ShortSideLength.Create(0.005f)) { Levels = 4, Sizes = Distribution.PerLevel(stops, 4) } };
}
