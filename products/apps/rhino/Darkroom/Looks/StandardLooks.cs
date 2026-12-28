using System.Numerics;
using Rasm.Editing.Values;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Film;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Print;
using Rasm.Imaging.Skies;
using Rasm.RhinoCommon.Settings;
using Rasm.Storage.Digests;
using Wacton.Unicolour;

namespace Darkroom.Looks;

// --- [VALUES] --------------------------------------------------------------------------

internal static class StandardLooks {
    private const string Halation = "halation";

    public static Seq<Look.Stack> Stacks { get; } = [
        Stack("4631370d-7180-015b-4fb1-831a122a7177", "Dusk",
            Light(0.28f), Warmth(6250d),
            Balance(shadows: new(0.84f, 1f, 1.2f, 0.92f), midtones: new(0.99f, 0.98f, 1.035f, 1.04f),
                highlights: new(1.1f, 0.99f, 0.83f, 1.01f), shadowChroma: 0.88f, highlightChroma: 0.9f),
            Bloom(share: 0.23f, threshold: 1.6f, reach: 0.13f, tint: new Unicolour("#FFD4A3")),
            Stock<Vignette>(new Vignette.Outline(Width: 1f, Height: 1f) { Elliptical = true, Highlights = 0.6f }, 0.17f),
            Grain(0.5f, 0.35f), Stock(ImageFormation.Default)),
        Stack("19344495-2b22-ab52-c776-860a176b138b", "Noon",
            Light(0.34f), Warmth(5650d),
            Stock(new PrimaryGrade(Contrast: 1.18f, Pivot: 0.22f, Vibrance: 0.11f, Saturation: 0.96f)),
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
            Stock(GlareScene.Halation with { Glare = GlareScene.Halation.Glare with { Threshold = 0.94f } }, 0.63f, key: Halation),
            Bloom(share: 0.09f, threshold: 1.6f, reach: 0.09f),
            Grain(1f, 1f, FilmStock.Vision3_500t), Stock(new ImageFormation(new ToneMapping.FilmPrint(FilmProcess.Tungsten)))),
        Stack("76a155c0-e31f-dc87-1d21-43626873fc49", "Mist",
            Light(0.22f), Warmth(6400d),
            Bloom(share: 0.12f, threshold: 1.34f, reach: 0.21f),
            Stock<Fog>(new Fog.Veil { Color = new Unicolour("#DCE5EA"), Amount = 0.16f }),
            Stock(new PrimaryGrade(Contrast: 0.88f, Saturation: 0.68f)),
            Stock(new ImageFormation(new ToneMapping.AgXView(AgXLook.MediumLowContrast)))),
        Stack("b2bffa9f-a0b7-5c8c-5bc0-d28fe60eeb54", "Cyanotype",
            Light(0.32f), Stock(new PrimaryGrade(Contrast: 1.04f)),
            Grain(0.4f, 0f), Stock(new ImageFormation(new ToneMapping.AgXView(AgXLook.MediumLowContrast))),
            Stock(new GradientMapping(PrintRamp(
                (0f, "#11264A"), (0.055f, "#174572"), (0.22f, "#4282AE"), (0.54f, "#A5C6D4"), (0.87f, "#F3F0E3"), (1f, "#FAF6EB"))),
                stage: EffectStage.Display)),
        Stack("b574fcf9-03c4-0486-9c05-645b347c0bfc", "Newsprint",
            Light(0.66f), Stock(new PrimaryGrade(Contrast: 1.08f, Saturation: 0f)),
            Stock(new ImageFormation(new ToneMapping.AgXView(AgXLook.MediumLowContrast))),
            Stock(InkPrint.BlackNewsprint)),
        Stack("6051e65d-2f82-f7b3-2aec-13640d1667ea", "Daylight",
            Warmth(6150d), Stock(new PrimaryGrade(Contrast: 1.04f, Vibrance: 0.06f)), Stock(ImageFormation.Default)),
        Stack("1778962f-314e-24f4-5abf-60ec9b33fb61", "Overcast",
            Light(0.25f), Warmth(6600d),
            Balance(shadows: new(0.93f, 1.02f, 1.08f, 1.16f), midtones: new(0.99f, 1.02f, 1.01f, 1.04f),
                highlights: new(1f, 1f, 0.98f, 0.95f), shadowChroma: 0.76f, highlightChroma: 0.9f),
            Stock(new PrimaryGrade(Contrast: 0.92f, Saturation: 0.87f)),
            Stock(new ImageFormation(new ToneMapping.AgXView(AgXLook.MediumLowContrast)))),
        Stack("6c641190-a8ee-989b-d796-9c138623ff33", "Warm",
            Warmth(7450d),
            Balance(shadows: new(0.96f, 0.98f, 1.04f, 0.96f), midtones: new(1.10f, 1.01f, 0.88f, 1.06f),
                highlights: new(1.06f, 1.02f, 0.93f, 1f), shadowChroma: 0.85f, highlightChroma: 0.82f),
            Stock(new PrimaryGrade(Contrast: 1.06f, Vibrance: 0.06f)), Stock(ImageFormation.Default)),
        Stack("63070256-a98e-1a7d-77ca-3e5cbc8b30ed", "Night",
            Light(-1.2f), Warmth(4900d),
            Balance(shadows: new(0.74f, 0.95f, 1.23f, 0.78f), midtones: new(0.87f, 0.96f, 1.18f, 0.95f),
                highlights: new(1.14f, 1.01f, 0.8f, 1.18f), shadowChroma: 0.67f, highlightChroma: 1.07f),
            Bloom(share: 0.17f, threshold: 0.9f, reach: 0.08f),
            Stock<Vignette>(new Vignette.Outline(Width: 1f, Height: 1f) { Elliptical = true, Highlights = 0.82f }, 0.24f),
            Stock(ImageFormation.Default)),
        Stack("3a075169-cfe0-61d0-1489-1ea2053cbc70", "Monochrome",
            Stock(new Monochrome(LensFilter.Yellow)), Stock(new PrimaryGrade(Contrast: 1.14f, Pivot: -0.5f)),
            Stock(new ImageFormation(new ToneMapping.AgXView(AgXLook.Greyscale)))),
        Stack("784217aa-2281-b391-65ca-505ab5d7c3d2", "Silver Print",
            Stock(new Monochrome(LensFilter.Orange)), Stock(new PrimaryGrade(Contrast: 1.03f)), Grain(1f, 0f, FilmStock.TriX400),
            Stock(new ImageFormation(new ToneMapping.FilmPrint(FilmProcess.Silver))),
            Stock(new GradientMapping(PrintRamp(
                (0f, "#24252A"), (0.16f, "#737374"), (0.58f, "#CCCBBD"), (1f, "#F8F2E3"))), stage: EffectStage.Display)),
        Stack("3db15b36-eaae-0e3d-28d2-502a7e51ed8f", "Print",
            Stock(new PrimaryGrade(Contrast: 1.08f, Saturation: 0.95f)),
            Stock(Vignette.Default, 0.21f), Stock(new ImageFormation(ToneMapping.FilmPrint.Default))),
        Stack("ac1695df-8476-e36f-f573-f3e8fc889543", "Film",
            Balance(shadows: new(1.02f, 0.985f, 0.95f, 1.05f), midtones: new(1.02f, 1.015f, 0.98f, 1f),
                highlights: new(0.99f, 1.01f, 1.03f, 0.96f), highlightChroma: 0.85f),
            Grain(1f, 0.5f), Stock(new ImageFormation(ToneMapping.FilmicView.Default))),
        Stack("9c53349e-9672-4278-993d-b9dfebf60fb2", "Slide",
            Warmth(6000d), Stock(LocalTone.Default), Stock(FilmPhotograph.Slide)),
        Stack("60842b8c-c2cb-468e-8602-0599c510e01f", "Portrait Film",
            Warmth(6300d), Stock(FilmPhotograph.Portrait)),
        Stack("67c25e44-c140-46aa-9f22-28dee8f2abb3", "Material Proof",
            Stock(new ImageFormation(new ToneMapping.PbrNeutral()))),
    ];

    public static Seq<Look.Single> Singles { get; } = toSeq(EffectCatalog.Standard.Kinds.DistinctBy(static kind => (kind.StateType, kind.Stage)))
        .Bind(static kind => kind.Looks.Map(look => new Look.Single(
            ContentKeys.Of(nameof(StandardLooks), hash => hash.Text(kind.Key).Text(look.Key)).Id, look.Name, LookPlace.Included, look.Effect))).Strict();

    private static Seq<Look.Stack> Variations { get; } = Stacks.Bind(static basis =>
        basis.Name switch {
            "Dusk" => [Variation(basis, "Amber Dusk", static effect => effect is Effect<WhiteBalance> white
                ? white with { State = new WhiteBalance(new(6950d)) } : effect is Effect<GlareScene>
                    ? Bloom(share: 0.33f, threshold: 1.6f, reach: 0.13f, tint: new Unicolour("#FFBD7D")) with { Id = effect.Id } : effect)],
            "Film 500T" => [Variation(basis, "Soft Print", static effect => effect is Effect<FilmGrain> grain
                ? grain with { State = grain.State with { Intensity = grain.State.Intensity * 0.55f } }
                : effect is Effect<GlareScene> { Kind.Key: Halation } halation ? halation with { Mix = halation.Mix.Value * 0.55f } : effect)],
            "Mist" => [Variation(basis, "Clear Mist", static effect => effect is Effect<Fog> fog ? fog with { Mix = fog.Mix.Value * 0.35f }
                : effect is Effect<GlareScene> bloom ? bloom with { Mix = bloom.Mix.Value * 0.7f } : effect)],
            _ => Seq<Look.Stack>(),
        }).Strict();

    private static Look.Stack Variation(Look.Stack basis, string name, Func<Effect, Effect> change)
        => new(ContentKeys.Of(nameof(StandardLooks), hash => ContentKeys.Id(hash, basis.Id).Text(name)).Id,
            name, LookPlace.Included, EffectChain.Validated(basis.Effects.Effects.Map(change), basis.Effects.Unread).ThrowIfFail()) {
            Basis = Some(new LookBasis(basis.Id, basis.Effects)),
        };

    public static Seq<Look> All { get; } = [.. Stacks, .. Variations, .. Singles];

    internal static Seq<Preset<SavedLook>> Presets { get; } = All.Map(static look => look.Preset.ThrowIfFail()).Strict();

    private static Look.Stack Stack(string id, string name, params Seq<Effect> effects)
        => new(new Guid(id), name, LookPlace.Included, EffectChain.Validated(effects).ThrowIfFail());

    private static Effect<GlareScene> Bloom(float share, float threshold, float reach, Option<Unicolour> tint = default)
        => Stock(GlareScene.Bloom with {
            Glare = GlareScene.Bloom.Glare with { Threshold = threshold, Tint = tint.IfNone(GlareScene.Bloom.Glare.Tint) },
            Causes = [new GlareCause { Kind = new GlareHalo { Share = new Vector3(share), Reach = new Vector3(reach) } }],
        }, key: "bloom");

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

    private static Effect<FilmGrain> Grain(float amount, float chroma, Option<FilmStock> stock = default)
        => Stock(FilmGrain.Default with { Intensity = amount, Chroma = chroma, Stock = stock.IfNone(FilmGrain.Default.Stock) });

    private static ColorRamp.Smooth PrintRamp(params Seq<(float At, string Ink)> stops)
        => new(stops.Map(static stop => new RampStop(new Unicolour(stop.Ink), Fraction.Clamped(stop.At))));

    private static Effect<T> Stock<T>(T state, float mix = 1f, EffectStage? stage = null, Option<string> key = default) where T : class, IEffect<T> {
        EffectKind<T> kind = EffectCatalog.Standard.Kinds.OfType<EffectKind<T>>()
            .Single(kind => (stage is null || kind.Stage == stage) && key.ForAll(held => string.Equals(kind.Key, held, StringComparison.Ordinal)));
        return kind.First with { State = state, Mix = mix };
    }
}
