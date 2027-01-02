using System.ComponentModel.DataAnnotations;
using System.Numerics;
using System.Text.Json;
using System.Text.Json.Serialization;
using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;
using SixLabors.ImageSharp.Processing.Processors.Quantization;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging.Color;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PaletteColor(Vector3 Oklab, float Share) {
    public Option<Vector2> Place { get; init; }

    public PaletteColor(Unicolour color, float share) : this(Gamut.Vector(color.ConvertToConfiguration(Configuration.Default).Oklab), share) { }

    public Unicolour Color => new(ColourSpace.Oklab, Oklab.X, Oklab.Y, Oklab.Z);
}

[JsonConverter(typeof(PaletteConverter))]
public sealed record Palette {
    public Seq<PaletteColor> Colors { get; }

    internal Palette(Seq<PaletteColor> colors) => Colors = colors.Strict();

    public static Palette Of(Unicolour color, params ReadOnlySpan<Unicolour> others) {
        Seq<Unicolour> colors = [color, .. others];
        float share = (float)(1d / colors.Count);
        return new Palette(colors.Map(held => new PaletteColor(held, share)));
    }

    public static Fin<Palette> Of(Seq<(Unicolour Color, double Share)> mix) {
        Seq<double> shares = mix.Map(static part => part.Share);
        return from positive in Fault.Unless(shares.ForAll(static share => share is >= 0d and < double.PositiveInfinity), ImagingReason.Range, shares)
               let total = Enumerable.Sum(shares)
               from finite in Fault.Unless(total is > 0d and < double.PositiveInfinity, ImagingReason.Range, shares)
               select new Palette(toSeq(mix.Filter(static part => part.Share > 0d).OrderByDescending(static part => part.Share))
                   .Map(part => new PaletteColor(part.Color, (float)(part.Share / total))));
    }

    public static Fin<Palette> Of(Seq<PaletteColor> colors)
        => colors.Filter(static color => color.Share is > 0f and < float.PositiveInfinity).Strict() switch {
            { IsEmpty: true } => Fault.Of(ImagingReason.NoSamples, colors.Count),
            var shown => new Palette(Shared(shown)),
        };

    public Fin<Palette> Without(PaletteColor color)
        => Colors.Filter(held => held != color) switch {
            { IsEmpty: true } => Fault.Of(ImagingReason.Degenerate, color),
            { Count: var left } when left == Colors.Count => this,
            var rest => new Palette(Shared(rest)),
        };

    public Palette Joined(Option<float> tolerance = default) {
        float distance = tolerance.IfNone(0.08f);
        return distance <= 0f ? this : new(Shared(toSeq(Colors.Map(static color => (Color: color, Even: color.Oklab / float.Cbrt(float.Max((float)color.Color.Xyz.Y, FrameStatistic.Floor))))
            .Aggregate(Lst<(PaletteColor Color, Vector3 Even)>.Empty, (kept, next) =>
                kept.Index()
                    .Select(pair => (Distance: Vector3.DistanceSquared(pair.Item.Even, next.Even), pair.Index))
                    .Where(candidate => candidate.Distance < distance * distance)
                    .DefaultIfEmpty((float.PositiveInfinity, -1))
                    .Min() switch {
                        (_, -1) => kept.Add(next),
                        (_, var index) => kept.SetItem(index, kept[index] with { Color = kept[index].Color with { Share = kept[index].Color.Share + next.Color.Share } }),
                    })
            .Select(static held => held.Color))));
    }

    private static Seq<PaletteColor> Shared(Seq<PaletteColor> colors) {
        float whole = colors.Sum(static color => color.Share);
        return toSeq(colors.OrderByDescending(static color => color.Share)).Map(color => color with { Share = color.Share / whole });
    }
}

file sealed class PaletteConverter : JsonConverter<Palette> {
    public override Palette Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => JsonSerializer.Deserialize<float[][]>(ref reader, JsonSerializerOptions.Strict) is { Length: > 0 } rows
            ? new Palette(toSeq(rows).Map(static row => row switch {
                [var l, var a, var b, var share] => new PaletteColor(new Vector3(l, a, b), share),
                [var l, var a, var b, var share, var x, var y] => new PaletteColor(new Vector3(l, a, b), share) { Place = new Vector2(x, y) },
                _ => throw new JsonException(nameof(PaletteColor)),
            }))
            : throw new JsonException(nameof(Palette));

    public override void Write(Utf8JsonWriter writer, Palette value, JsonSerializerOptions options)
        => JsonSerializer.Serialize(writer, value.Colors.Map(static float[] (color) =>
            [color.Oklab.X, color.Oklab.Y, color.Oklab.Z, color.Share, .. color.Place.ToSeq().Bind(static point => Seq(point.X, point.Y))]).ToArray(), JsonSerializerOptions.Strict);
}

public sealed record PaletteClustering(int Count = QuantizerConstants.MaxColors) {
    public uint Iterations { get; init; } = 20;
    public Option<uint> MaximumSamples { get; init; }
    public Option<Gamut> OklabSource { get; init; }
}

public readonly union PaletteColors(PaletteClustering, Seq<Unicolour>);

public sealed record PaletteReduction(
    PaletteColors Colors,
    Dither Method,
    [property: Range(0d, double.PositiveInfinity)] [property: Usual(0d, 1d)]
        float DitherStrength = 1f) : IEffect<PaletteReduction> {
    public static PaletteReduction Default { get; } = new(new PaletteClustering(16), Dither.FloydSteinberg);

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

    public Option<EffectReach> Reach(EffectContext context)
        => Colors is Seq<Unicolour> stated ? context.Table(stated).ToOption().Bind(lights => Reduced(lights, context).Reach(context)) : None;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => (Colors switch {
            PaletteClustering derived => Fin.Succ<Either<PaletteClustering, Picture>>(derived with { Count = int.Clamp(derived.Count, QuantizerConstants.MinColors, QuantizerConstants.MaxColors) }),
            Seq<Unicolour> stated => context.Table(stated).Map(static Either<PaletteClustering, Picture> (lights) => lights),
        }).Map(colors => Some<EffectResult>(new Picture.Quantized(input, Reduced(colors, context))));

    private QuantizationScheme.Palettized Reduced(Either<PaletteClustering, Picture> colors, EffectContext context)
        => new(colors, Method, DitherStrength, Clock.At(context).Period) { First = context.Origin };

    private static PaletteReduction Stated(Seq<Unicolour> colors) => Default with { Colors = colors };
}
