using Rasm.Imaging.Effects;
using Rasm.Imaging.Effects.Atmosphere;
using Rasm.Imaging.Effects.Optics;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Media;
using Rasm.Storage.Digests;
using UnitsNet;
using Wacton.Unicolour;

namespace Darkroom.Looks;

// --- [VALUES] --------------------------------------------------------------------------

internal static class StandardLooks {
    public static Seq<Look.Stack> Stacks { get; } = [
        Stack("4631370d-7180-015b-4fb1-831a122a7177", "Dusk",
            Light(0.28f), Warmth(6250d),
            Balance(shadows: new(0.84f, 1f, 1.2f, 0.92f), midtones: new(0.99f, 0.98f, 1.035f, 1.04f),
                highlights: new(1.1f, 0.99f, 0.83f, 1.01f), shadowChroma: 0.88f, highlightChroma: 0.9f),
            Stock(Bloom.Default with {
                Strength = 0.3f, Threshold = float.Log2(1.6f), Size = ShortSideLength.Create(0.13f),
                Tint = new Unicolour("#FFD4A3"),
            }),
            Stock<Vignette>(new Vignette.Outline(Width: 1f, Height: 1f) { Elliptical = true, Highlights = 0.6f }, 0.17f),
            Grain(0.026f, 0.12f), Stock(ImageFormation.Default)),
        Stack("19344495-2b22-ab52-c776-860a176b138b", "Noon",
            Light(0.34f), Warmth(5650d),
            Stock(new ContrastGrade(Amount: 1.18f, Pivot: 0.22f, Vibrance: 0.11f, Saturation: 0.96f)),
            Stock(new ImageFormation(new ToneMapping.AgXView(AgXLook.MediumHighContrast)))),
        Stack("cb29e07f-e3eb-0a78-f941-f21ba1ec4109", "Film 500T",
            Light(0.2f), Warmth(5700d),
            Stock(ToneZones.Default with {
                Zones = ToneZones.Default.Zones with {
                    Blacks = ToneZones.Default.Zones.Blacks with { Master = 1.045f },
                    Shadows = ToneZones.Default.Zones.Shadows with { Blue = 1.10f, Red = 0.96f, Start = 0.15f, Width = -5f },
                    Midtones = ToneZones.Default.Zones.Midtones with { Red = 1.035f, Blue = 0.98f },
                    Highlights = ToneZones.Default.Zones.Highlights with { Red = 1.055f, Blue = 0.96f, Master = 0.95f, Start = 1.25f, Width = 5.5f },
                },
            }),
            Stock(Halation.Default with { Threshold = 0.94f, Radius = ShortSideLength.Create(PixelExtent.Reference.Share(11d)) }, 0.63f),
            Stock(Bloom.Default with { Threshold = 0.7f, Strength = 0.12f, Size = ShortSideLength.Create(0.09f) }),
            Grain(0.075f, 0.16f), Stock(new ImageFormation(new ToneMapping.FilmPrint(FilmStock.Nostalgia)))),
        Stack("76a155c0-e31f-dc87-1d21-43626873fc49", "Mist",
            Light(0.22f), Warmth(6400d),
            Stock(Bloom.Default with { Threshold = 0.42f, Strength = 0.15f, Size = ShortSideLength.Create(0.21f) }),
            Stock<Fog>(new Fog.Veil { Color = new Unicolour("#DCE5EA"), Amount = 0.16f }),
            Stock(new ContrastGrade(Amount: 0.88f, Saturation: 0.68f)),
            Stock(new ImageFormation(new ToneMapping.AgXView(AgXLook.MediumLowContrast)))),
        Stack("b2bffa9f-a0b7-5c8c-5bc0-d28fe60eeb54", "Cyanotype",
            Light(0.32f), Stock(new ContrastGrade(Amount: 1.04f)),
            Grain(0.022f, 0f), Stock(new ImageFormation(new ToneMapping.AgXView(AgXLook.MediumLowContrast))),
            Stock(new GradientMapping(PrintRamp(
                (0f, "#11264A"), (0.055f, "#174572"), (0.22f, "#4282AE"), (0.54f, "#A5C6D4"), (0.87f, "#F3F0E3"), (1f, "#FAF6EB"))),
                stage: EffectStage.Display)),
        Stack("b574fcf9-03c4-0486-9c05-645b347c0bfc", "Newsprint",
            Light(0.66f), Stock(new ContrastGrade(Amount: 1.08f, Saturation: 0f)),
            Stock(new ImageFormation(new ToneMapping.AgXView(AgXLook.MediumLowContrast))),
            Stock(Halftone.Default with {
                Paper = new Unicolour("#E9E1CB"),
                KeyColor = new Unicolour("#292521"),
                Key = Halftone.Default.Key with { Angle = Angle.FromDegrees(37d) },
                Size = ShortSideLength.Create(PixelExtent.Reference.Share(8d)),
                DotGain = 0.08f,
                InkGamma = 2.25f,
            })),
        Stack("6051e65d-2f82-f7b3-2aec-13640d1667ea", "Daylight",
            Warmth(6150d), Stock(new ContrastGrade(Amount: 1.04f, Vibrance: 0.06f)), Stock(ImageFormation.Default)),
        Stack("1778962f-314e-24f4-5abf-60ec9b33fb61", "Overcast",
            Light(0.25f), Warmth(6600d),
            Balance(shadows: new(0.93f, 1.02f, 1.08f, 1.16f), midtones: new(0.99f, 1.02f, 1.01f, 1.04f),
                highlights: new(1f, 1f, 0.98f, 0.95f), shadowChroma: 0.76f, highlightChroma: 0.9f),
            Stock(new ContrastGrade(Amount: 0.92f, Saturation: 0.87f)),
            Stock(new ImageFormation(new ToneMapping.AgXView(AgXLook.MediumLowContrast)))),
        Stack("6c641190-a8ee-989b-d796-9c138623ff33", "Warm",
            Warmth(7450d),
            Balance(shadows: new(0.96f, 0.98f, 1.04f, 0.96f), midtones: new(1.10f, 1.01f, 0.88f, 1.06f),
                highlights: new(1.06f, 1.02f, 0.93f, 1f), shadowChroma: 0.85f, highlightChroma: 0.82f),
            Stock(new ContrastGrade(Amount: 1.06f, Vibrance: 0.06f)), Stock(ImageFormation.Default)),
        Stack("63070256-a98e-1a7d-77ca-3e5cbc8b30ed", "Night",
            Light(-1.2f), Warmth(4900d),
            Balance(shadows: new(0.74f, 0.95f, 1.23f, 0.78f), midtones: new(0.87f, 0.96f, 1.18f, 0.95f),
                highlights: new(1.14f, 1.01f, 0.8f, 1.18f), shadowChroma: 0.67f, highlightChroma: 1.07f),
            Stock(Bloom.Default with { Strength = 0.22f, Threshold = -0.15f, Size = ShortSideLength.Create(0.08f) }),
            Stock<Vignette>(new Vignette.Outline(Width: 1f, Height: 1f) { Elliptical = true, Highlights = 0.82f }, 0.24f),
            Stock(ImageFormation.Default)),
        Stack("3a075169-cfe0-61d0-1489-1ea2053cbc70", "Monochrome",
            Stock(new ContrastGrade(Amount: 1.14f, Pivot: -0.5f)),
            Stock(new ImageFormation(new ToneMapping.AgXView(AgXLook.Greyscale)))),
        Stack("784217aa-2281-b391-65ca-505ab5d7c3d2", "Silver Print",
            Stock(new ContrastGrade(Amount: 1.03f, Saturation: 0f)), Grain(0.061f, 0f),
            Stock(new ImageFormation(new ToneMapping.FilmPrint(FilmStock.Silver with {
                PrintCharacteristic = FilmCharacteristic.Default with { Toe = new(0.42f, 0.24f), Shoulder = new(0.64f, 0.83f) },
            }))),
            Stock(new GradientMapping(PrintRamp(
                (0f, "#24252A"), (0.16f, "#737374"), (0.58f, "#CCCBBD"), (1f, "#F8F2E3"))), stage: EffectStage.Display)),
        Stack("3db15b36-eaae-0e3d-28d2-502a7e51ed8f", "Print",
            Stock(new ContrastGrade(Amount: 1.08f, Saturation: 0.95f)),
            Stock(Vignette.Default, 0.21f), Stock(new ImageFormation(ToneMapping.FilmPrint.Default))),
        Stack("ac1695df-8476-e36f-f573-f3e8fc889543", "Film",
            Balance(shadows: new(1.02f, 0.985f, 0.95f, 1.05f), midtones: new(1.02f, 1.015f, 0.98f, 1f),
                highlights: new(0.99f, 1.01f, 1.03f, 0.96f), highlightChroma: 0.85f),
            Grain(0.06f, 0.19f), Stock(new ImageFormation(ToneMapping.FilmicView.Default))),
        Stack("67c25e44-c140-46aa-9f22-28dee8f2abb3", "Material Proof",
            Stock(new ImageFormation(new ToneMapping.PbrNeutral()))),
    ];

    public static Seq<Look.Single> Singles { get; } = toSeq(EffectCatalog.Standard.Kinds.DistinctBy(static kind => (kind.StateType, kind.Stage)))
        .Bind(static kind => kind.Looks.Map(look => new Look.Single(
            ContentKeys.Of(nameof(StandardLooks), hash => ContentKeys.Id(hash, kind.Id).Text(look.Key)).Id, look.Name, LookPlace.Included, look.Effect))).Strict();

    private static Seq<Look.Stack> Variations { get; } = Stacks.Bind(static basis =>
        basis.Name switch {
            "Dusk" => [Variation(basis, "Amber Dusk", static effect => effect is Effect<WhiteBalance> white
                ? white with { State = new WhiteBalance(new(6950d)) } : effect is Effect<Bloom> bloom
                    ? bloom with { State = bloom.State with { Tint = new Unicolour("#FFBD7D"), Strength = 0.42f } } : effect)],
            "Film 500T" => [Variation(basis, "Soft Print", static effect => effect is Effect<FilmGrain> grain
                ? grain with { State = grain.State with { Intensity = grain.State.Intensity * 0.55f } }
                : effect is Effect<Halation> halation ? halation with { Mix = halation.Mix * 0.55f } : effect)],
            "Mist" => [Variation(basis, "Clear Mist", static effect => effect is Effect<Fog> fog ? fog with { Mix = fog.Mix * 0.35f }
                : effect is Effect<Bloom> bloom ? bloom with { Mix = bloom.Mix * 0.7f } : effect)],
            _ => Seq<Look.Stack>(),
        }).Strict();

    private static Look.Stack Variation(Look.Stack basis, string name, Func<Effect, Effect> change)
        => new(ContentKeys.Of(nameof(StandardLooks), hash => ContentKeys.Id(hash, basis.Id).Text(name)).Id,
            name, LookPlace.Included, EffectChain.Validated(basis.Effects.Effects.Map(change), basis.Effects.Unread).ThrowIfFail()) {
            Basis = Some(new LookBasis(basis.Id, basis.Effects)),
        };

    public static Seq<Look> All { get; } = [.. Stacks, .. Variations, .. Singles];

    private static readonly HashMap<Guid, Look> s_byId = toHashMap(All.DistinctBy(static look => look.Id).Select(static look => (look.Id, look)));

    internal static Option<Look> Find(Guid id) => s_byId.Find(id);

    private static Look.Stack Stack(string id, string name, params Seq<Effect> effects)
        => new(new Guid(id), name, LookPlace.Included, EffectChain.Validated(effects).ThrowIfFail());

    private static Effect<SceneExposure> Light(float stops) => Stock(new SceneExposure(stops));

    private static Effect<WhiteBalance> Warmth(double kelvins) => Stock(new WhiteBalance(new(kelvins)));

    private static Effect<ColorWheels> Balance(GradingRgbm shadows, GradingRgbm midtones, GradingRgbm highlights, float shadowChroma = 1f, float highlightChroma = 1f)
        => Stock(ColorWheels.Default with {
            Wheels = ColorWheels.Default.Wheels with {
                Shadows = shadows,
                Midtones = midtones,
                Highlights = highlights,
                ShadowSaturation = shadowChroma,
                HighlightSaturation = highlightChroma,
            },
        });

    private static Effect<FilmGrain> Grain(float amount, float chroma)
        => Stock(FilmGrain.Default with { Intensity = amount, Chroma = chroma, Shadows = 0.55f, Midtones = 0.9f, Highlights = 0.22f });

    private static ColorRamp.Smooth PrintRamp(params Seq<(float At, string Ink)> stops)
        => new(stops.Map(static stop => new Stop(new ColorValue.Fixed(new Unicolour(stop.Ink)), Fraction.Clamped(stop.At))));

    private static Effect<T> Stock<T>(T state, float mix = 1f, EffectStage? stage = null) where T : class, IEffect<T> {
        EffectKind<T> kind = EffectCatalog.Standard.Kinds.OfType<EffectKind<T>>().Single(kind => stage is null || kind.Stage == stage);
        return new Effect<T>(kind.Id, kind, state) { Mix = mix, Where = kind.Where, Exposure = kind.Exposure.IfNone(0f) };
    }
}
