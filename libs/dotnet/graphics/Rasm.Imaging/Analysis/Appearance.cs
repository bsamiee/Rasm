using System.ComponentModel;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Serialization;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using static Rasm.Imaging.Analysis.AnalysisTypes;

namespace Rasm.Imaging.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Pattern of a picture at each octave of size, from the finest up")]
public sealed record TextureStatistics([property: Description("Wavelength of the first octave as a share of the width of the picture")] float Finest, Seq<Appearance_octave> Octaves);

[Description("How a picture looks, in the few numbers a search compares. Store it beside the picture it measures")]
[JsonConverter(typeof(AppearanceConverter))]
public sealed record Appearance {
    public required Palette Palette { get; init; }

    [Description("None for colors stated without a picture, or a part under sixteen pixels across")]
    public Option<TextureStatistics> Texture { get; init; }

    [Description("Real width of the picture, none when unknown")]
    public Option<UnitsNet.Length> Width { get; init; }

    internal Appearance_measurement Measurement {
        get {
            Appearance_color[] colors = [.. Palette.Colors.Map(static color => new Appearance_color { lab = color.Oklab, share = color.Share })];
            return new Appearance_measurement {
                colors = colors.Length > appearance_most_colors ? Gathered(colors) : colors,
                octaves = Texture.Map(static texture => texture.Octaves.ToArray()).IfNone([]),
                color_count = (uint)int.Min(colors.Length, appearance_most_colors),
                octave_count = (uint)Texture.Map(static texture => texture.Octaves.Count).IfNone(0),
                finest = Texture.Map(static texture => texture.Finest).IfNone(1f),
                width = (float)Width.Map(static width => (double)width.Meters).IfNone(0d),
            };
        }
    }

    // --- [CREATION]

    public static Appearance Of(Palette colors) => new() { Palette = colors };

    public static Fin<Appearance> Measured(PixelFrame picture, PictureRegion region)
        => region.Swatch(picture).Bind(swatch => Read(swatch, region.Width));

    private static unsafe Fin<Appearance> Read(PixelFrame swatch, Option<UnitsNet.Length> width) {
        (uint columns, uint rows) = ((uint)swatch.Size.Width, (uint)swatch.Size.Height);
        using SpanOwner<float> workspace = SpanOwner<float>.Allocate((int)appearance_workspace(columns, rows));
        Appearance_measurement measured;
        fixed (float* pixels = swatch.Block)
        fixed (float* scratch = workspace.Span)
            measured = appearance_measured((Vector4*)pixels, columns, rows, 0f, scratch);
        return measured.color_count is 0u
            ? Fault.Of(ImagingReason.NoSamples, (columns, rows))
            : new Appearance {
                Palette = new Palette(toSeq(((ReadOnlySpan<Appearance_color>)measured.colors)[..(int)measured.color_count].ToArray()).Map(static color => new PaletteColor(color.lab, color.share))),
                Texture = measured.octave_count > 0u
                    ? Some(new TextureStatistics(measured.finest, toSeq(((ReadOnlySpan<Appearance_octave>)measured.octaves)[..(int)measured.octave_count].ToArray())))
                    : None,
                Width = width.Filter(static held => (double)held.Meters is > 0d and < double.PositiveInfinity),
            };
    }

    private static unsafe Appearance_color[] Gathered(Appearance_color[] colors) {
        Appearance_color* held = stackalloc Appearance_color[2 * appearance_most_colors];
        fixed (Appearance_color* stated = colors)
            return new ReadOnlySpan<Appearance_color>(held, appearance_ranked(held, appearance_gathered(stated, colors.Length, held, held + appearance_most_colors))).ToArray();
    }
}

file sealed class AppearanceConverter : JsonConverter<Appearance> {
    private sealed record Stored(Palette Colors, float[] Octaves, float Finest, double Width);

    private static readonly JsonSerializerOptions s_json = new(JsonSerializerOptions.Strict) { PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower };

    public override Appearance Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        Stored stored = JsonSerializer.Deserialize<Stored>(ref reader, s_json) ?? throw new JsonException(nameof(Appearance));
        Appearance_octave[] octaves = MemoryMarshal.Cast<float, Appearance_octave>(stored.Octaves).ToArray();
        return octaves.Length <= appearance_most_octaves && MemoryMarshal.Cast<Appearance_octave, float>(octaves).Length == stored.Octaves.Length
            ? new Appearance {
                Palette = stored.Colors,
                Texture = octaves.Length > 0 ? Some(new TextureStatistics(stored.Finest, toSeq(octaves))) : None,
                Width = stored.Width > 0d ? Some(UnitsNet.Length.FromMeters(stored.Width)) : None,
            }
            : throw new JsonException($"{nameof(Appearance)} holds {stored.Octaves.Length} numbers for up to {appearance_most_octaves} octaves");
    }

    public override void Write(Utf8JsonWriter writer, Appearance value, JsonSerializerOptions options)
        => JsonSerializer.Serialize(writer, new Stored(
            value.Palette,
            MemoryMarshal.Cast<Appearance_octave, float>(value.Texture.Map(static texture => texture.Octaves.ToArray()).IfNone([])).ToArray(),
            value.Texture.Map(static texture => texture.Finest).IfNone(0f),
            value.Width.Map(static width => (double)width.Meters).IfNone(0d)), s_json);
}
