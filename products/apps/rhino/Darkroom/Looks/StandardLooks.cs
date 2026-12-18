using Rasm.Data;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using UnitsNet;
using Wacton.Unicolour;

namespace Darkroom.Looks;

// --- [STOCK] ---------------------------------------------------------------------------

internal static class StandardLooks {
    public static Seq<Look.Stack> Stacks { get; } = [
        Stack("Dusk", Light(0.3f), Warmth(7200d),
            Stock(Bloom.Default with {
                Strength = 0.42f, Threshold = float.Log2(1.6f), Size = ShortSideLength.Create(0.3f),
                Tint = new Unicolour(ColourSpace.RgbLinear, 1d, 0.83d, 0.7d),
            }, 0.65f),
            Stock<Vignette>(new Vignette.Outline(Width: 1f, Height: 1f) { Elliptical = true, Highlights = 0.6f }, 0.18f),
            Stock(new ContrastGrade(Amount: 1.08f, Saturation: 1.05f)),
            Stock(FilmGrain.Default with { Intensity = 0.035f, Chroma = 0.12f }, 0.55f), Stock(ImageFormation.Default)),
        Stack("Noon", Light(0.9f), Warmth(5600d),
            Stock(new ContrastGrade(Amount: 1.07f, Pivot: 0.4f, Vibrance: 0.12f)), Stock(ImageFormation.Default)),
        Stack("Film 500T", Light(0.2f), Warmth(5750d),
            Stock(ColorWheels.Default with {
                Wheels = ColorWheels.Default.Wheels with {
                    Shadows = new GradingRgbm(0.94f, 1f, 1.08f, 1f),
                    Highlights = new GradingRgbm(1.045f, 1f, 0.92f, 1f),
                    HighlightSaturation = 0.85f,
                },
            }),
            Stock(Halation.Default with { Threshold = 0.78f, Radius = ShortSideLength.Create(PixelExtent.Reference.Share(14d)) }, 0.72f),
            Stock(Bloom.Default with { Threshold = 0.7f, Strength = 0.17f, Size = ShortSideLength.Create(0.11f) }, 0.5f),
            Stock(FilmGrain.Default with { Intensity = 0.10f, Chroma = 0.18f, Shadows = 0.6f, Midtones = 0.9f, Highlights = 0.25f }, 0.85f),
            Stock(new ImageFormation(new ToneMapping.FilmPrint(FilmStock.Nostalgia)))),
        Stack("Mist", Light(0.42f), Warmth(6450d),
            Stock(Bloom.Default with { Threshold = 0.5f, Strength = 0.22f, Size = ShortSideLength.Create(0.24f) }, 0.8f),
            Stock<Fog>(new Fog.Veil { Color = new Unicolour(ColourSpace.Rgb, 0.88d, 0.92d, 0.96d), Amount = 0.22f }),
            Stock(new ContrastGrade(Amount: 0.96f, Saturation: 0.72f)),
            Stock(new ImageFormation(new ToneMapping.AgXView(AgXLook.MediumLowContrast)))),
        Stack("Blueprint", Light(0.4f), Stock(ImageFormation.Default),
            Stock(EdgeDetect.Default with {
                Perceptual = true,
                Softening = ShortSideLength.Create(PixelExtent.Reference.Share(2.8d)),
                LowThreshold = 0.1f,
                HighThreshold = 0.2f,
                Rendering = new EdgeRendering.Lines {
                    Fill = new Unicolour(ColourSpace.Rgb, 0.07d, 0.16d, 0.34d),
                    Line = new Unicolour(ColourSpace.Rgb, 0.81d, 0.89d, 0.98d),
                    Width = Some<Varying<ShortSideLength>>(ShortSideLength.Create(PixelExtent.Reference.Share(1.8d))),
                    WidthByStrength = 0.25f,
                    ToneStrength = 0.24f,
                    ToneSoftening = ShortSideLength.Create(PixelExtent.Reference.Share(5d)),
                },
            })) with { Name = "Cyanotype" },
        Stack("Newsprint", Light(1.1f), Warmth(6500d), Stock(new ContrastGrade(Amount: 0.96f, Saturation: 0f)),
            Stock(ImageFormation.Default), Stock(Halftone.Default with {
                Paper = new Unicolour(ColourSpace.Rgb, 0.95d, 0.93d, 0.88d),
                KeyColor = new Unicolour(ColourSpace.Rgb, 0.13d, 0.13d, 0.15d),
                Key = Halftone.Default.Key with { Angle = Angle.FromDegrees(37d) },
                Size = ShortSideLength.Create(PixelExtent.Reference.Share(10d)),
                DotGain = 0.02f,
                InkGamma = 2.7f,
            })),
        Stack("Daylight", Warmth(5600d), Stock(ImageFormation.Default)),
        Stack("Overcast", Light(0.25f), Warmth(6500d), Stock(new ImageFormation(new ToneMapping.AgXView(AgXLook.MediumLowContrast)))),
        Stack("Warm", Warmth(7800d), Stock(new ImageFormation(new ToneMapping.AgXView(AgXLook.MediumHighContrast)))),
        Stack("Night", Light(-1.25f), Warmth(3800d), Stock(Bloom.Default, 0.4f), Stock(ImageFormation.Default)),
        Stack("Monochrome", Stock(new ImageFormation(new ToneMapping.AgXView(AgXLook.Greyscale)))),
        Stack("Silver Print",
            Stock(new ContrastGrade(Amount: 0.97f, Saturation: 0f)),
            Stock(FilmGrain.Default with { Intensity = 0.065f, Chroma = 0f, Shadows = 0.3f, Midtones = 0.85f, Highlights = 0.2f }, 0.65f),
            Stock(new ImageFormation(new ToneMapping.FilmPrint(FilmStock.Silver with {
                PrintCharacteristic = FilmCharacteristic.Default with { Toe = new(0.42f, 0.24f), Shoulder = new(0.64f, 0.83f) },
            })))),
        Stack("Print", Stock(new ImageFormation(ToneMapping.FilmPrint.Default)), Stock(Vignette.Default, 0.25f)),
        Stack("Film", Stock(new ImageFormation(ToneMapping.FilmicView.Default)), Stock(FilmGrain.Default)),
    ];

    public static Seq<Look.Single> Singles { get; } = toSeq(EffectCatalog.Standard.Kinds.DistinctBy(static kind => kind.StateType))
        .Bind(static kind => kind.Looks.Map(look => new Look.Single(
            ContentKeys.Of(nameof(StandardLooks), hash => hash.Id(kind.Id).Text(look.Name)).Id, look.Name, LookPlace.Included, look.Effect))).Strict();

    public static Seq<Look> All { get; } = [.. Stacks, .. Singles];

    private static Look.Stack Stack(string name, params Seq<Effect> effects)
        => new(
            ContentKeys.Of(nameof(StandardLooks), hash => hash.Text(name)).Id,
            name, LookPlace.Included, EffectChain.Validated(effects).ThrowIfFail());

    private static Effect<SceneExposure> Light(float stops) => Stock(new SceneExposure(stops));

    private static Effect<WhiteBalance> Warmth(double kelvins) => Stock(new WhiteBalance(new(kelvins)));

    private static Effect<T> Stock<T>(T state, float mix = 1f) where T : class, IEffect<T> {
        EffectKind<T> kind = EffectCatalog.Standard.Kinds.OfType<EffectKind<T>>().Single();
        return new Effect<T>(kind.Id, kind, state) { Mix = mix, Where = kind.Where, Exposure = kind.Exposure.IfNone(0f) };
    }
}
