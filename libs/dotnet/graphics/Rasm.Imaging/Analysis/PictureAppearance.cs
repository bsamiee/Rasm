using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Serialization;
using CommunityToolkit.HighPerformance.Buffers;
using CommunityToolkit.HighPerformance.Helpers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using UnitsNet;
using static Rasm.Imaging.Analysis.AnalysisTypes;

namespace Rasm.Imaging.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Pattern of a picture at each octave of size, from the finest up")]
public sealed record TextureStatistics([property: Description("Wavelength of the first octave as a share of the width of the picture")] float Finest, Seq<Appearance_octave> Octaves);

[Description("How a picture looks, in the few numbers a search compares. Store it beside the picture it measures")]
[JsonConverter(typeof(AppearanceConverter))]
public sealed record PictureAppearance {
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

    public static PictureAppearance Of(Palette colors) => new() { Palette = colors };

    public static Fin<PictureAppearance> Measured(PixelFrame picture, PictureRegion region)
        => region.Swatch(picture).Bind(swatch => Read(swatch, region.Width));

    private static unsafe Fin<PictureAppearance> Read(PixelFrame swatch, Option<UnitsNet.Length> width) {
        (uint columns, uint rows) = ((uint)swatch.Size.Width, (uint)swatch.Size.Height);
        using SpanOwner<float> workspace = SpanOwner<float>.Allocate((int)appearance_workspace(columns, rows));
        Appearance_measurement measured;
        fixed (float* pixels = swatch.Block)
        fixed (float* scratch = workspace.Span)
            measured = appearance_measured((Vector4*)pixels, columns, rows, 0f, scratch);
        return measured.color_count is 0u
            ? Fault.Of(ImagingReason.NoSamples, (columns, rows))
            : new PictureAppearance {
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

file sealed class AppearanceConverter : JsonConverter<PictureAppearance> {
    private sealed record Stored(Palette Colors, float[] Octaves, float Finest, double Width);

    private static readonly JsonSerializerOptions s_json = new(JsonSerializerOptions.Strict) { PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower };

    public override PictureAppearance Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        Stored stored = JsonSerializer.Deserialize<Stored>(ref reader, s_json) ?? throw new JsonException(nameof(PictureAppearance));
        Appearance_octave[] octaves = MemoryMarshal.Cast<float, Appearance_octave>(stored.Octaves).ToArray();
        return octaves.Length <= appearance_most_octaves && MemoryMarshal.Cast<Appearance_octave, float>(octaves).Length == stored.Octaves.Length
            ? new PictureAppearance {
                Palette = stored.Colors,
                Texture = octaves.Length > 0 ? Some(new TextureStatistics(stored.Finest, toSeq(octaves))) : None,
                Width = stored.Width > 0d ? Some(UnitsNet.Length.FromMeters(stored.Width)) : None,
            }
            : throw new JsonException($"{nameof(PictureAppearance)} holds {stored.Octaves.Length} numbers for up to {appearance_most_octaves} octaves");
    }

    public override void Write(Utf8JsonWriter writer, PictureAppearance value, JsonSerializerOptions options)
        => JsonSerializer.Serialize(writer, new Stored(
            value.Palette,
            MemoryMarshal.Cast<Appearance_octave, float>(value.Texture.Map(static texture => texture.Octaves.ToArray()).IfNone([])).ToArray(),
            value.Texture.Map(static texture => texture.Finest).IfNone(0f),
            value.Width.Map(static width => (double)width.Meters).IfNone(0d)), s_json);
}

public sealed record ColorDifference {
    [Description("0 for the same colors, 1 for two unrelated materials")]
    public required float Distance { get; init; }

    [Description("Light the comparison assumed on the second picture over the first, in stops")]
    public required float Stops { get; init; }

    [Description("What that light adds for long, medium and short waves beside its stops")]
    public required Vector3 Tint { get; init; }

    [Description("Which colors went together, by falling share of the picture")]
    public required Seq<(PaletteColor First, PaletteColor Second, float Share)> Matches { get; init; }
}

public sealed record TextureDifference {
    [Description("0 for the same pattern at the same size, 1 for two unrelated materials")]
    public required float Distance { get; init; }

    [Description("Size of the second pattern over the first, 2 for twice as coarse. None unless both widths are known")]
    public required Option<float> Coarseness { get; init; }

    [Description("Width at which the first picture would match the second, when only the second width is known")]
    public required Option<UnitsNet.Length> ImpliedWidth { get; init; }

    [Description("Turn that brings the first pattern onto the second")]
    public required Angle Turn { get; init; }

    [Description("Contrast of the second picture over the first")]
    public required float Contrast { get; init; }

    [Description("Variation of color of the second picture over the first")]
    public required float Chroma { get; init; }

    [Description("Difference in how sharp and how one-sided the marks are, 1 for two unrelated materials")]
    public required float Edges { get; init; }

    [Description("Difference in how the pattern runs after the turn, 1 for two unrelated materials")]
    public required float Direction { get; init; }

    [Description("Above 0 when the second pattern repeats more evenly")]
    public required float Regularity { get; init; }
}

[Description("How far the second appearance is from the first, and why")]
public sealed record AppearanceDifference {
    [Description("Color and texture together at the weights of the search, infinite where neither can be compared")]
    public required float Distance { get; init; }

    public required ColorDifference Color { get; init; }

    [Description("None when either side has no texture")]
    public required Option<TextureDifference> Texture { get; init; }
}

[Description("What counts when pictures are ranked by how close they look")]
public sealed record AppearanceSearch {
    private readonly struct Comparing(Appearance_measurement query, Appearance_measurement[] looks, Appearance_comparison settings, Appearance_difference[] found) : IAction {
        public unsafe void Invoke(int i) {
            float* workspace = stackalloc float[appearance_comparison_workspace];
            (Appearance_measurement first, Appearance_measurement second) = (query, looks[i]);
            found[i] = appearance_difference(&first, &second, settings, workspace);
        }
    }

    public static AppearanceSearch Default { get; } = new();

    [Description("Weight of color, 0 to leave it out")]
    [Range(0f, float.MaxValue)] public float Color { get; init; } = 1f;

    [Description("Weight of texture, 0 to leave it out. Colors stated without a picture are compared by color alone")]
    [Range(0f, float.MaxValue)] public float Texture { get; init; } = 2f;

    [Description("Usual difference of exposure between two pictures in stops, 0 to take colors as they stand")]
    [Range(0f, 8f)] public float Stops { get; init; } = 1f;

    [Description("Usual difference of tint between their lamps, 0 for lamps of one color")]
    [Range(0f, 1f)] public float Tint { get; init; } = 0.15f;

    [Description("Share of each picture whose color may go without a match, such as mortar or a window")]
    [Range(0f, 0.9f)] public float Unmatched { get; init; }

    [Description("Whether a pattern that runs another way is a different pattern")]
    public bool Upright { get; init; }

    public AppearanceDifference Difference(PictureAppearance first, PictureAppearance second) => Rank(first, Seq(second), identity)[0].Difference;

    [Description("Every candidate with its difference from the query, nearest first")]
    public Seq<(T Item, AppearanceDifference Difference)> Rank<T>(PictureAppearance query, Seq<T> candidates, Func<T, PictureAppearance> appearance) {
        Appearance_measurement first = query.Measurement;
        Appearance_measurement[] looks = [.. candidates.Map(candidate => appearance(candidate).Measurement)];
        Appearance_difference[] found = new Appearance_difference[looks.Length];
        Appearance_comparison settings = new() { stops = Stops, tint = Tint, unmatched = float.Clamp(Unmatched, 0f, 0.9f), turning = Upright ? 0u : 1u };
        ParallelHelper.For(0, looks.Length, new Comparing(first, looks, settings, found), 16);
        return toSeq(candidates.Map((candidate, index) => (Item: candidate, Difference: Explained(first, looks[index], found[index]))).OrderBy(static row => row.Difference.Distance)).Strict();
    }

    private AppearanceDifference Explained(Appearance_measurement first, Appearance_measurement second, Appearance_difference found) {
        (bool compared, bool sized, bool known) = (found.texture.compared > 0u, first.width > 0f, second.width > 0f);
        float texture = first.octave_count > 0u ? Texture : 0f;
        float distance = (Color * found.color.distance + texture * (compared ? found.texture.distance : 1f)) / (Color + texture);
        float stops = Vector3.Sum(found.color.light) / 3f;
        float[] matches = ((ReadOnlySpan<float>)found.color.matches).ToArray();
        return new AppearanceDifference {
            Distance = float.IsNaN(distance) ? float.PositiveInfinity : distance,
            Color = new ColorDifference {
                Distance = found.color.distance,
                Stops = stops,
                Tint = found.color.light - new Vector3(stops),
                Matches = toSeq(matches.Index().Where(static match => match.Item > 0f).OrderByDescending(static match => match.Item).Select(match =>
                    (First: Stated(first.colors[match.Index / appearance_most_colors]), Second: Stated(second.colors[match.Index % appearance_most_colors]), Share: match.Item))).Strict(),
            },
            Texture = compared
                ? Some(new TextureDifference {
                    Distance = found.texture.distance,
                    Coarseness = sized && known ? Some(float.Exp2(found.texture.octaves)) : None,
                    ImpliedWidth = !sized && known ? Some(UnitsNet.Length.FromMeters((double)float.Exp2(found.texture.octaves))) : None,
                    Turn = Angle.FromRadians((double)found.texture.turn),
                    Contrast = float.Exp2(found.texture.contrast),
                    Chroma = float.Exp2(found.texture.chroma),
                    Edges = found.texture.edges,
                    Direction = found.texture.direction,
                    Regularity = found.texture.regularity,
                })
                : None,
        };

        static PaletteColor Stated(Appearance_color color) => new(color.lab, color.share);
    }
}
