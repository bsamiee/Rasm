using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Serialization;
using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;
using SixLabors.ImageSharp.Processing.Processors.Quantization;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging.Color;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PaletteColor(Vector3 Oklab, [property: Description("Share of the whole")] float Share) {
    public PaletteColor(Unicolour color, float share) : this(Gamut.Vector(color.ConvertToConfiguration(Configuration.Default).Oklab), share) { }

    [Description("Middle of what shows the color, as a share of the picture")]
    public Option<Vector2> Place { get; init; }

    public Unicolour Color => new(ColourSpace.Oklab, Oklab.X, Oklab.Y, Oklab.Z);
}

[Description("Colors with their shares, by falling share, adding up to one")]
[JsonConverter(typeof(PaletteConverter))]
public sealed record Palette {
    internal Palette(Seq<PaletteColor> colors) => Colors = colors.Strict();

    public Seq<PaletteColor> Colors { get; }

    public static Palette Of(Unicolour color, params ReadOnlySpan<Unicolour> others) {
        Unicolour[] colors = [color, .. others];
        return Mixed(toSeq(colors).Map(static held => (held, 1d)));
    }

    [Description("Shares are relative weights and need not add up to anything")]
    public static Fin<Palette> Of(Seq<(Unicolour Color, double Share)> mix)
        => Fault.Unless(
                mix.ForAll(static part => part.Share is >= 0d and < double.PositiveInfinity) && mix.Sum(static part => part.Share) is > 0d and < double.PositiveInfinity,
                ImagingReason.Range, mix.Map(static part => part.Share))
            .Map(_ => Mixed(mix.Filter(static part => part.Share > 0d)));

    [Description("Colors with the shares and places a picture shows them at")]
    public static Fin<Palette> Of(Seq<PaletteColor> colors)
        => colors.Filter(static color => color.Share is > 0f and < float.PositiveInfinity).Strict() switch {
            { IsEmpty: true } => Fault.Of(ImagingReason.NoSamples, colors.Count),
            var shown => new Palette(Shared(shown)),
        };

    [Description("The mix without one of its colors, the others in their proportions")]
    public Fin<Palette> Without(PaletteColor color)
        => Colors.Filter(held => held != color) switch {
            { IsEmpty: true } => Fault.Of(ImagingReason.Degenerate, color),
            { Count: var left } when left == Colors.Count => this,
            var rest => new Palette(Shared(rest)),
        };

    [Description("The mix with colors that differ in brightness alone as one, at the place and the brightness of the widest")]
    public Palette Joined()
        => new(Shared(toSeq(Colors.Map(static color => (Color: color, Even: color.Oklab / float.Cbrt(float.Max((float)color.Color.Xyz.Y, FrameStatistic.Floor))))
            .Aggregate(Lst<(PaletteColor Color, Vector3 Even)>.Empty, static (kept, next) =>
                kept.Index()
                    .Select(pair => (Distance: Vector3.DistanceSquared(pair.Item.Even, next.Even), pair.Index))
                    .Where(static candidate => candidate.Distance < 0.08f * 0.08f)
                    .DefaultIfEmpty((float.PositiveInfinity, -1))
                    .Min() switch {
                        (_, -1) => kept.Add(next),
                        (_, var index) => kept.SetItem(index, kept[index] with { Color = kept[index].Color with { Share = kept[index].Color.Share + next.Color.Share } }),
                    })
            .Select(static held => held.Color))));

    private static Seq<PaletteColor> Shared(Seq<PaletteColor> colors) {
        float whole = colors.Sum(static color => color.Share);
        return toSeq(colors.OrderByDescending(static color => color.Share)).Map(color => color with { Share = color.Share / whole });
    }

    private static Palette Mixed(Seq<(Unicolour Color, double Share)> mix) {
        double total = mix.Sum(static part => part.Share);
        return new Palette(toSeq(mix.OrderByDescending(static part => part.Share)).Map(part => new PaletteColor(part.Color, (float)(part.Share / total))));
    }
}

file sealed class PaletteConverter : JsonConverter<Palette> {
    public override Palette Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        Vector4[] rows = JsonSerializer.Deserialize<float[]>(ref reader, JsonSerializerOptions.Strict) is { Length: > 0 } lanes && lanes.Length % 4 is 0
            ? MemoryMarshal.Cast<float, Vector4>(lanes).ToArray()
            : throw new JsonException($"{nameof(Palette)} holds no rows of lightness, green to red, blue to yellow and share");
        return new Palette(toSeq(rows).Map(static row => new PaletteColor(row.AsVector3(), row.W)));
    }

    public override void Write(Utf8JsonWriter writer, Palette value, JsonSerializerOptions options)
        => JsonSerializer.Serialize(writer, value.Colors.Bind(static color => Seq(color.Oklab.X, color.Oklab.Y, color.Oklab.Z, color.Share)).ToArray(), JsonSerializerOptions.Strict);
}

[Description("Colors a picture is reduced to")]
public closed record PaletteColors {
    [Description("Colors the picture holds most of")]
    public sealed record Derived([property: Description("Colors kept, held to the quantizer's bounds, and none for its most")] Option<int> Count = default) : PaletteColors;

    [Description("Colors chosen for it")]
    public sealed record Stated(Seq<Unicolour> Colors) : PaletteColors;
}

public sealed record PaletteReduction(
    PaletteColors Colors,
    Dither Method,
    [property: Description("0 maps each light to its nearest palette color, 1 dithers at the method's full strength")][property: Range(0d, double.PositiveInfinity)] [property: Usual(0d, 1d)]
        float DitherStrength = 1f) : IEffect<PaletteReduction> {
    public static PaletteReduction Default { get; } = new(new PaletteColors.Derived(Some(16)), Dither.FloydSteinberg);

    public static PaletteReduction Lithograph { get; } = Stated([
        new(ColourSpace.Rgb, 0.13d, 0.14d, 0.17d), new(ColourSpace.Rgb, 0.25d, 0.39d, 0.47d), new(ColourSpace.Rgb, 0.48d, 0.51d, 0.38d),
        new(ColourSpace.Rgb, 0.67d, 0.32d, 0.26d), new(ColourSpace.Rgb, 0.78d, 0.60d, 0.34d), new(ColourSpace.Rgb, 0.94d, 0.90d, 0.81d),
    ]);

    public static PaletteReduction Cyanotype { get; } = Stated([
        new(ColourSpace.Rgb, 0.06d, 0.15d, 0.24d), new(ColourSpace.Rgb, 0.12d, 0.32d, 0.47d), new(ColourSpace.Rgb, 0.37d, 0.59d, 0.71d),
        new(ColourSpace.Rgb, 0.73d, 0.82d, 0.84d), new(ColourSpace.Rgb, 0.96d, 0.94d, 0.85d),
    ]);

    public static PaletteReduction Primaries { get; } = Stated([Css.Black, Css.Red, Css.Lime, Css.Blue, Css.Yellow, Css.Magenta, Css.Cyan, Css.White]);

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Clock.Reseeding;

    private static PaletteReduction Stated(Seq<Unicolour> colors) => Default with { Colors = new PaletteColors.Stated(colors) };

    public Option<EffectReach> Reach(EffectContext context)
        => Colors is PaletteColors.Stated stated ? context.Table(stated.Colors).ToOption().Bind(lights => Reduced(lights, context).Reach(context)) : None;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => (Colors switch {
            PaletteColors.Derived { Count: var count } => Fin.Succ<Either<int, Picture>>(int.Clamp(count.IfNone(QuantizerConstants.MaxColors), QuantizerConstants.MinColors, QuantizerConstants.MaxColors)),
            PaletteColors.Stated stated => context.Table(stated.Colors).Map(static Either<int, Picture> (lights) => lights),
        }).Map(colors => Some<EffectResult>(new Picture.Quantized(input, Reduced(colors, context))));

    private QuantizationScheme.Palettized Reduced(Either<int, Picture> colors, EffectContext context)
        => new(colors, Method, DitherStrength, Clock.At(context).Period) { First = context.Origin };
}
