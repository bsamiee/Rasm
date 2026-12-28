using System.ComponentModel;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Serialization;
using Wacton.Unicolour;

namespace Rasm.Imaging.Color;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PaletteColor(Vector3 Oklab, [property: Description("Share of the whole")] float Share) {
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

    [Description("The mix without one of its colors, the others in their proportions")]
    public Fin<Palette> Without(PaletteColor color)
        => Colors.Filter(held => held != color) switch {
            { IsEmpty: true } => Fault.Of(ImagingReason.Degenerate, color),
            { Count: var left } when left == Colors.Count => this,
            var rest => new Palette(rest.Map(held => held with { Share = held.Share / rest.Sum(static kept => kept.Share) })),
        };

    private static Palette Mixed(Seq<(Unicolour Color, double Share)> mix) {
        double total = mix.Sum(static part => part.Share);
        return new Palette(toSeq(mix.OrderByDescending(static part => part.Share)).Map(part =>
            new PaletteColor(Gamut.Vector(part.Color.ConvertToConfiguration(Configuration.Default).Oklab), (float)(part.Share / total))));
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
