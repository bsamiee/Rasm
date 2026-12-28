using System.ComponentModel;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using SixLabors.ImageSharp.Processing.Processors.Quantization;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging.Print;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record PaletteSource {
    public sealed record Reduced(Option<int> Colors) : PaletteSource {
        public int Count => int.Clamp(Colors.IfNone(QuantizerConstants.MaxColors), QuantizerConstants.MinColors, QuantizerConstants.MaxColors);
    }

    public sealed record Mapped(PixelPass Lights) : PaletteSource;
}

public sealed record Palettized(PaletteSource Source, Dither Method, float Strength, uint Period = 0u) : QuantizationScheme;

public sealed record PaletteReduction(
    [property: Description("Colors the palette derives from the picture, held to the quantizer's bounds, and none for its most")] Option<int> Colors,
    Dither Method,
    [property: Description("0 maps each light to its nearest palette color, 1 dithers at the method's full strength")]
        float DitherStrength = 1f) : IEffect<PaletteReduction>, IDomains<PaletteReduction> {
    public static Seq<DomainRule<PaletteReduction>> Domains { get; } = [
        DomainRule.Of(static (PaletteReduction state) => state.DitherStrength, static _ => Scale.Free with { Usual = Some((0d, 1d)) }),
    ];

    public static PaletteReduction Default { get; } = new(Some(16), Dither.FloydSteinberg);

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Clock.Reseeding;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Fault.Unless(DitherStrength is >= 0f and < float.PositiveInfinity, ImagingReason.Range, DitherStrength)
            .Map(_ => Some<EffectResult>(new PixelPass.Quantized(input, new Palettized(
                new PaletteSource.Reduced(Colors), Method, DitherStrength, Clock.At(context).Period))));
}

public sealed record PaletteMapping(
    Seq<Unicolour> Palette,
    Dither Method,
    [property: Description("0 maps each light to its nearest palette color, 1 dithers at the method's full strength")]
        float DitherStrength = 1f) : IEffect<PaletteMapping>, IDomains<PaletteMapping> {
    public static Seq<DomainRule<PaletteMapping>> Domains { get; } = [
        DomainRule.Of(static (PaletteMapping state) => state.DitherStrength, static _ => Scale.Free with { Usual = Some((0d, 1d)) }),
    ];

    public static PaletteMapping Lithograph { get; } = new([
        new(ColourSpace.Rgb, 0.13d, 0.14d, 0.17d), new(ColourSpace.Rgb, 0.25d, 0.39d, 0.47d), new(ColourSpace.Rgb, 0.48d, 0.51d, 0.38d),
        new(ColourSpace.Rgb, 0.67d, 0.32d, 0.26d), new(ColourSpace.Rgb, 0.78d, 0.60d, 0.34d), new(ColourSpace.Rgb, 0.94d, 0.90d, 0.81d),
    ], Dither.FloydSteinberg);

    public static PaletteMapping Cyanotype { get; } = new([
        new(ColourSpace.Rgb, 0.06d, 0.15d, 0.24d), new(ColourSpace.Rgb, 0.12d, 0.32d, 0.47d), new(ColourSpace.Rgb, 0.37d, 0.59d, 0.71d),
        new(ColourSpace.Rgb, 0.73d, 0.82d, 0.84d), new(ColourSpace.Rgb, 0.96d, 0.94d, 0.85d),
    ], Dither.FloydSteinberg);

    public static PaletteMapping Primaries { get; } = new([Css.Black, Css.Red, Css.Lime, Css.Blue, Css.Yellow, Css.Magenta, Css.Cyan, Css.White], Dither.FloydSteinberg);

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public static PaletteMapping Default => Lithograph;

    public EffectNeeds Needs => Clock.Reseeding;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from strength in Fault.Unless(DitherStrength is >= 0f and < float.PositiveInfinity, ImagingReason.Range, DitherStrength)
           from lights in context.Table(Palette)
           select Some<EffectResult>(new PixelPass.Quantized(input, new Palettized(
               new PaletteSource.Mapped(lights), Method, DitherStrength, Clock.At(context).Period)));
}
