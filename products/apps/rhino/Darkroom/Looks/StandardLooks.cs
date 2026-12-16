using Rasm.Data;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;

namespace Darkroom.Looks;

// --- [STOCK] ---------------------------------------------------------------------------

internal static class StandardLooks {
    public static Seq<Look.Stack> Stacks { get; } = [
        Stack("Dusk", Light(0.15f), Warmth(6900d), Stock(Bloom.Default, 0.6f), Stock(Vignette.Default, 0.7f),
            Stock(new ContrastGrade(Amount: 1.06f, Saturation: 1.04f)), Stock(ImageFormation.Default), Stock(FilmGrain.Default, 0.7f)),
        Stack("Noon", Light(0.9f), Warmth(5600d), Stock(new ContrastGrade(Amount: 0.94f, Saturation: 0.9f)), Stock(ImageFormation.Default)),
        Stack("Film 500T", Light(0.35f), Warmth(5200d), Stock(Halation.Default, 0.8f), Stock(Bloom.Default, 0.5f),
            Stock(new ImageFormation(new ToneMapping.FilmPrint(FilmStock.Nostalgia))),
            Stock(FilmGrain.Default with { Size = ShortSideLength.Create(PixelExtent.Reference.Share(1.5d)) }, 0.7f)),
        Stack("Mist", Light(-0.1f), Warmth(6500d), Stock(Fog.Haze with { Amount = 0.8f }), Stock(Bloom.Default, 0.8f),
            Stock(new ContrastGrade(Amount: 0.95f, Saturation: 0.8f)), Stock(ImageFormation.Default)),
        Stack("Blueprint", Light(0.4f), Warmth(6500d), Stock(ImageFormation.Default), Stock(GeometryOutline.Default)),
        Stack("Newsprint", Light(1.1f), Warmth(6500d), Stock(new ContrastGrade(Amount: 1.05f, Saturation: 0f)),
            Stock(ImageFormation.Default), Stock(Halftone.Default, 0.35f)),
        Stack("Daylight", Warmth(5600d), Stock(ImageFormation.Default)),
        Stack("Overcast", Light(0.25f), Warmth(6500d), Stock(new ImageFormation(new ToneMapping.AgXView(AgXLook.MediumLowContrast)))),
        Stack("Warm", Warmth(4500d), Stock(new ImageFormation(new ToneMapping.AgXView(AgXLook.MediumHighContrast)))),
        Stack("Night", Light(-1.25f), Warmth(3800d), Stock(Bloom.Default, 0.4f), Stock(ImageFormation.Default)),
        Stack("Monochrome", Stock(new ImageFormation(new ToneMapping.AgXView(AgXLook.Greyscale)))),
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

    private static Effect<WhiteBalance> Warmth(double kelvins) => Stock(new WhiteBalance(new Wacton.Unicolour.Temperature(kelvins)));

    private static Effect<T> Stock<T>(T state, float mix = 1f) where T : class, IEffect<T> {
        EffectKind<T> kind = EffectCatalog.Standard.Kinds.OfType<EffectKind<T>>().Single();
        return new Effect<T>(kind.Id, kind, state) { Mix = mix, Where = kind.Where, Exposure = kind.Exposure.IfNone(0f) };
    }
}
