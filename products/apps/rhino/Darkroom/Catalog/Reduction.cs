using System.Text.Json.Serialization;
using Darkroom.Chain;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Wacton.Unicolour;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
internal sealed partial class KuwaharaKind {
    public static readonly KuwaharaKind Classic = new("classic", double.Floor, static (_, input, _, radius) => Kuwahara.Quadrants(input, radius));
    public static readonly KuwaharaKind Anisotropic = new("anisotropic", static pixels => pixels, static (state, input, extent, radius) =>
        Kuwahara.Sectors(input, radius, state.Uniformity.Pixels(extent) / 3d, state.Sharpness, state.Eccentricity));

    [UseDelegateFromConstructor]
    public partial double Radius(double pixels);

    [UseDelegateFromConstructor]
    public partial Fin<PixelPass> Filtered(Painterly state, PixelPass input, PixelExtent extent, double radius);
}

internal sealed record Posterize(int Levels, float RetainHue, float DitherStrength) : IPixelStage<Posterize> {
    public static Posterize Default { get; } = new(8 + 1, 0f, 0f);

    public Option<ShortSideLength> DitherCell { get; init; }

    public static Fin<Option<PixelPass>> Pass(Posterize state, PixelPass input, PassContext context)
        => from levels in Quantizer.Validated(state.Levels)
           from scheme in QuantizationScheme.Posterized.Validated(levels, state.DitherStrength, state.RetainHue, state.DitherCell.Map(cell => (float)cell.Pixels(context.Extent)).IfNone(1f))
           select Some<PixelPass>(new PixelPass.Quantized(input, scheme));
}

internal sealed record PaletteReduction(Option<int> Colors, [property: JsonPropertyName("Dithering")] Dither Method, float DitherStrength) : IPixelStage<PaletteReduction> {
    public static PaletteReduction Default { get; } = new(None, Dither.FloydSteinberg, 1f);

    public static Fin<Option<PixelPass>> Pass(PaletteReduction state, PixelPass input, PassContext context)
        => Some<PixelPass>(new PixelPass.Quantized(input, new QuantizationScheme.Palette(new PaletteSource.Reduced(state.Colors), state.Method, state.DitherStrength)));
}

internal sealed record PaletteMapping(Seq<Unicolour> Palette, [property: JsonPropertyName("Dithering")] Dither Method, float DitherStrength) : IPixelStage<PaletteMapping> {
    public static PaletteMapping Default { get; } = new(
        [.. Seq((0d, 0d, 0d), (1d, 0d, 0d), (0d, 1d, 0d), (0d, 0d, 1d), (1d, 1d, 0d), (1d, 0d, 1d), (0d, 1d, 1d), (1d, 1d, 1d)).Map(static corner => new Unicolour(ColourSpace.Rgb, corner))],
        Dither.FloydSteinberg, 1f);

    public static Fin<Option<PixelPass>> Pass(PaletteMapping state, PixelPass input, PassContext context)
        => RampTables.Table(RampTables.Lights(state.Palette, context.Working), context)
            .Map(lights => Some<PixelPass>(new PixelPass.Quantized(input, new QuantizationScheme.Palette(new PaletteSource.Mapped(lights), state.Method, state.DitherStrength))));
}

internal sealed record Painterly(KuwaharaKind Kind, ShortSideLength Size, ShortSideLength Uniformity, float Sharpness, float Eccentricity) : IPixelStage<Painterly> {
    public static Painterly Default { get; } = new(KuwaharaKind.Anisotropic, ShortSideLength.Create(6f / ReferenceFrame.Height), ShortSideLength.Create(4f / ReferenceFrame.Height), 1f, 1f);

    public static Fin<Option<PixelPass>> Pass(Painterly state, PixelPass input, PassContext context)
        => state.Kind.Radius(state.Size.Pixels(context.Extent)) switch {
            0d => Option<PixelPass>.None,
            var radius => state.Kind.Filtered(state, input, context.Extent, radius).Map(static pass => Some(pass)),
        };
}
