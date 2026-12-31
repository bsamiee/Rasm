using System.Numerics;
using Darkroom.Grading;
using Rasm.Editing.Values;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Film;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Print;
using Rasm.Imaging.Skies;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.Storage.Digests;
using Wacton.Unicolour;

namespace Darkroom.Looks;

// --- [VALUES] --------------------------------------------------------------------------

internal static class StandardLooks {
    private static readonly Effect<GlareScene> s_halation = EffectCatalog.Standard.Kinds.OfType<EffectKind<GlareScene>>().Single(static kind => kind.State == GlareScene.Halation).First;
    private static readonly Effect<GradientMapping> s_toning = EffectCatalog.Standard.Kinds.OfType<EffectKind<GradientMapping>>().Single(static kind => kind.Stage == EffectStage.Display).First;

    // --- [CATALOG]

    internal static Seq<PresetEntry<SavedLook>> Presets { get; } = Looks.Map(static look => look.Preset.ThrowIfFail()).Strict();

    private static Seq<Look> Looks => [
        .. Varied(Stack("4631370d-7180-015b-4fb1-831a122a7177", "Dusk",
            Light(0.28f), Warmth(6250d),
            Balance(shadows: new(0.84f, 1f, 1.2f, 0.92f), midtones: new(0.99f, 0.98f, 1.035f, 1.04f),
                highlights: new(1.1f, 0.99f, 0.83f, 1.01f), shadowChroma: 0.88f, highlightChroma: 0.9f),
            Bloom(share: 0.23f, threshold: 1.6f, reach: 0.13f, tint: new Unicolour("#FFD4A3")),
            Stock<Vignette>(new Vignette.Outline(Width: 1f, Height: 1f) { Elliptical = true, Highlights = 0.6f }, 0.17f),
            Grain(0.5f, 0.35f), Stock(ImageFormation.Default)),
            "Amber Dusk", static effect => effect switch {
                Effect<WhiteBalance> => Warmth(6950d),
                Effect<GlareScene> => Bloom(share: 0.33f, threshold: 1.6f, reach: 0.13f, tint: new Unicolour("#FFBD7D")),
                _ => effect,
            }),
        Stack("19344495-2b22-ab52-c776-860a176b138b", "Noon",
            Light(0.34f), Warmth(5650d),
            Primary(contrast: 1.18f, pivot: 0.22f, vibrance: 0.11f, saturation: 0.96f),
            Stock(new ImageFormation(new ToneMapping.AgXView(AgXLook.MediumHighContrast)))),
        .. Varied(Stack("cb29e07f-e3eb-0a78-f941-f21ba1ec4109", "Film 500T",
            Light(0.2f), Warmth(5700d),
            Stock(ToneZones.Default with {
                Blacks = ToneZones.Default.Blacks with { Master = 1.045f },
                Shadows = ToneZones.Default.Shadows with { Blue = 1.10f, Red = 0.96f, Start = 0.15f, Width = -5f },
                Midtones = ToneZones.Default.Midtones with { Red = 1.035f, Blue = 0.98f },
                Highlights = ToneZones.Default.Highlights with { Red = 1.055f, Blue = 0.96f, Master = 0.95f, Start = 1.25f, Width = 5.5f },
            }),
            s_halation with { State = s_halation.State with { Glare = s_halation.State.Glare with { Threshold = 0.94f }, Size = 0.86f }, Mix = 0.63f },
            Bloom(share: 0.09f, threshold: 1.6f, reach: 0.09f),
            Grain(1f, 1f, FilmStock.Vision3_500t), Stock(new ImageFormation(new ToneMapping.FilmPrint(FilmProcess.Tungsten)))),
            "Soft Print", static effect => effect switch {
                Effect<FilmGrain> grain => grain with { State = grain.State with { Intensity = grain.State.Intensity * 0.55f } },
                Effect<GlareScene> halation when halation.Of == s_halation.Of => halation with { Mix = halation.Mix.Value * 0.55f },
                _ => effect,
            }),
        .. Varied(Stack("76a155c0-e31f-dc87-1d21-43626873fc49", "Mist",
            Light(0.22f), Warmth(6400d),
            Bloom(share: 0.12f, threshold: 1.34f, reach: 0.21f),
            Stock<Fog>(new Fog.Veil { Color = new Unicolour("#DCE5EA"), Amount = 0.16f }),
            Primary(contrast: 0.88f, saturation: 0.68f),
            Stock(new ImageFormation(new ToneMapping.AgXView(AgXLook.MediumLowContrast)))),
            "Clear Mist", static effect => effect switch {
                Effect<Fog> fog => fog with { Mix = fog.Mix.Value * 0.35f },
                Effect<GlareScene> bloom => bloom with { Mix = bloom.Mix.Value * 0.7f },
                _ => effect,
            }),
        Stack("b2bffa9f-a0b7-5c8c-5bc0-d28fe60eeb54", "Cyanotype",
            Light(0.32f), Primary(contrast: 1.04f),
            Grain(0.4f, 0f), Stock(new ImageFormation(new ToneMapping.AgXView(AgXLook.MediumLowContrast))),
            Toning((0f, "#11264A"), (0.055f, "#174572"), (0.22f, "#4282AE"), (0.54f, "#A5C6D4"), (0.87f, "#F3F0E3"), (1f, "#FAF6EB"))),
        Stack("b574fcf9-03c4-0486-9c05-645b347c0bfc", "Newsprint",
            Light(0.66f), Primary(contrast: 1.08f, saturation: 0f),
            Stock(new ImageFormation(new ToneMapping.AgXView(AgXLook.MediumLowContrast))),
            Stock(InkPrint.BlackNewsprint)),
        Stack("6051e65d-2f82-f7b3-2aec-13640d1667ea", "Daylight",
            Warmth(6150d), Primary(contrast: 1.04f, vibrance: 0.06f), Stock(ImageFormation.Default)),
        Stack("1778962f-314e-24f4-5abf-60ec9b33fb61", "Overcast",
            Light(0.25f), Warmth(6600d),
            Balance(shadows: new(0.93f, 1.02f, 1.08f, 1.16f), midtones: new(0.99f, 1.02f, 1.01f, 1.04f),
                highlights: new(1f, 1f, 0.98f, 0.95f), shadowChroma: 0.76f, highlightChroma: 0.9f),
            Primary(contrast: 0.92f, saturation: 0.87f),
            Stock(new ImageFormation(new ToneMapping.AgXView(AgXLook.MediumLowContrast)))),
        Stack("6c641190-a8ee-989b-d796-9c138623ff33", "Warm",
            Warmth(7450d),
            Balance(shadows: new(0.96f, 0.98f, 1.04f, 0.96f), midtones: new(1.10f, 1.01f, 0.88f, 1.06f),
                highlights: new(1.06f, 1.02f, 0.93f, 1f), shadowChroma: 0.85f, highlightChroma: 0.82f),
            Primary(contrast: 1.06f, vibrance: 0.06f), Stock(ImageFormation.Default)),
        Stack("63070256-a98e-1a7d-77ca-3e5cbc8b30ed", "Night",
            Light(-1.2f), Warmth(4900d),
            Balance(shadows: new(0.74f, 0.95f, 1.23f, 0.78f), midtones: new(0.87f, 0.96f, 1.18f, 0.95f),
                highlights: new(1.14f, 1.01f, 0.8f, 1.18f), shadowChroma: 0.67f, highlightChroma: 1.07f),
            Bloom(share: 0.17f, threshold: 0.9f, reach: 0.08f),
            Stock<Vignette>(new Vignette.Outline(Width: 1f, Height: 1f) { Elliptical = true, Highlights = 0.82f }, 0.24f),
            Stock(ImageFormation.Default)),
        Stack("3a075169-cfe0-61d0-1489-1ea2053cbc70", "Monochrome",
            Stock(new Monochrome(LensFilter.Yellow)), Primary(contrast: 1.14f, pivot: -0.5f),
            Stock(new ImageFormation(new ToneMapping.AgXView(AgXLook.Greyscale)))),
        Stack("784217aa-2281-b391-65ca-505ab5d7c3d2", "Silver Print",
            Stock(new Monochrome(LensFilter.Orange)), Primary(contrast: 1.03f), Grain(1f, 0f, FilmStock.TriX400),
            Stock(new ImageFormation(new ToneMapping.FilmPrint(FilmProcess.Silver))),
            Toning((0f, "#24252A"), (0.16f, "#737374"), (0.58f, "#CCCBBD"), (1f, "#F8F2E3"))),
        Stack("3db15b36-eaae-0e3d-28d2-502a7e51ed8f", "Print",
            Primary(contrast: 1.08f, saturation: 0.95f),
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
            Stock(new ImageFormation(ToneMapping.PbrNeutral))),
        .. toSeq(EffectCatalog.Standard.Kinds.DistinctBy(static kind => (kind.StateType, kind.Stage))).Bind(static kind => kind.Looks.Map(Look (look) => new Look.Single(
            ContentKeys.Of(nameof(StandardLooks), hash => hash.Text(kind.Key).Text(look.Key)).Id, look.Name, None, look.Effect))),
    ];

    // --- [BUILDERS]

    private static Look.Stack Stack(string id, string name, params Seq<Effect> effects) => new(new Guid(id), name, None, EffectChain.Validated(effects).ThrowIfFail());

    private static Seq<Look> Varied(Look.Stack basis, string name, Func<Effect, Effect> change)
        => [basis, basis with {
            Id = ContentKeys.Of(nameof(StandardLooks), hash => ContentKeys.Id(hash, basis.Id).Text(name)).Id,
            Name = name,
            Effects = EffectChain.Validated(basis.Effects.Effects.Map(change)).ThrowIfFail(),
            Basis = Some(new LookBasis(basis.Id, basis.Effects)),
        }];

    private static Effect<GlareScene> Bloom(float share, float threshold, float reach, Option<Unicolour> tint = default)
        => Stock(GlareScene.Bloom with {
            Glare = GlareScene.Bloom.Glare with { Threshold = threshold, Tint = tint.IfNone(GlareScene.Bloom.Glare.Tint) },
            Causes = [new GlareCause { Kind = new GlareHalo { Share = new Vector3(share), Reach = new Vector3(reach) } }],
        });

    private static Effect<SceneExposure> Light(float stops) => Stock(new SceneExposure(stops));
    private static Effect<WhiteBalance> Warmth(double kelvins) => Stock(new WhiteBalance(new(kelvins)));

    private static Effect<GradingPrimary> Primary(float contrast, float pivot = 0f, float vibrance = 0f, float saturation = 1f)
        => Stock<GradingPrimary>(new GradingPrimary.Linear {
            Contrast = GradingRgbm.Unit with { Master = contrast }, Pivot = pivot, Vibrance = vibrance, Saturation = saturation,
        });

    private static Effect<ColorWheels> Balance(GradingRgbm shadows, GradingRgbm midtones, GradingRgbm highlights, float shadowChroma = 1f, float highlightChroma = 1f)
        => Stock(ColorWheels.Default with {
            Shadows = shadows,
            Midtones = midtones,
            Highlights = highlights,
            ShadowSaturation = shadowChroma,
            HighlightSaturation = highlightChroma,
        });

    private static Effect<FilmGrain> Grain(float amount, float chroma, Option<FilmStock> stock = default)
        => Stock(FilmGrain.Default with { Intensity = amount, Chroma = chroma, Stock = stock.IfNone(FilmGrain.Default.Stock) });

    private static Effect<GradientMapping> Toning(params Seq<(float At, string Ink)> stops)
        => s_toning with { State = new GradientMapping(new ColorRamp.Smooth(stops.Map(static stop => new RampStop(new Unicolour(stop.Ink), Fraction.Clamped(stop.At))))) };

    private static Effect<T> Stock<T>(T state, float mix = 1f) where T : class, IEffect<T> => Effect<T>.Basis with { State = state, Mix = mix };
}
