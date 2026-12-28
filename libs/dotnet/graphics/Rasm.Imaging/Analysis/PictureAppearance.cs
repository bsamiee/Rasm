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

public sealed record TextureStatistics(float Finest, Seq<imaging_appearance_octave> Octaves);

[JsonConverter(typeof(AppearanceConverter))]
public sealed record PictureAppearance {
    public required Palette Palette { get; init; }

    public Option<TextureStatistics> Texture { get; init; }

    public Option<UnitsNet.Length> Width { get; init; }

    internal imaging_appearance_measurement Measurement {
        get {
            imaging_appearance_color[] colors = [.. Palette.Colors.Map(static color => new imaging_appearance_color { lab = color.Oklab, share = color.Share })];
            return new imaging_appearance_measurement {
                colors = colors.Length > imaging_appearance_most_colors ? Gathered(colors) : colors,
                octaves = Texture.Map(static texture => texture.Octaves.ToArray()).IfNone([]),
                color_count = (uint)int.Min(colors.Length, imaging_appearance_most_colors),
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
        using SpanOwner<float> workspace = SpanOwner<float>.Allocate((int)imaging_appearance_workspace(columns, rows));
        imaging_appearance_measurement measured;
        fixed (float* pixels = swatch.Block)
        fixed (float* scratch = workspace.Span)
            measured = imaging_appearance_measured((Vector4*)pixels, columns, rows, 0f, scratch);
        return measured.color_count is 0u
            ? Fault.Of(ImagingReason.NoSamples, (columns, rows))
            : new PictureAppearance {
                Palette = new Palette(toSeq(((ReadOnlySpan<imaging_appearance_color>)measured.colors)[..(int)measured.color_count].ToArray()).Map(static color => new PaletteColor(color.lab, color.share))),
                Texture = measured.octave_count > 0u
                    ? Some(new TextureStatistics(measured.finest, toSeq(((ReadOnlySpan<imaging_appearance_octave>)measured.octaves)[..(int)measured.octave_count].ToArray())))
                    : None,
                Width = width.Filter(static held => (double)held.Meters is > 0d and < double.PositiveInfinity),
            };
    }

    private static unsafe imaging_appearance_color[] Gathered(imaging_appearance_color[] colors) {
        imaging_appearance_color* held = stackalloc imaging_appearance_color[2 * imaging_appearance_most_colors];
        fixed (imaging_appearance_color* stated = colors)
            return new ReadOnlySpan<imaging_appearance_color>(held, imaging_appearance_gathered(stated, colors.Length, held, held + imaging_appearance_most_colors)).ToArray();
    }
}

file sealed class AppearanceConverter : JsonConverter<PictureAppearance> {
    private sealed record Stored(Palette Colors, float[] Octaves, float Finest, double Width);

    private static readonly JsonSerializerOptions s_json = new(JsonSerializerOptions.Strict) { PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower };

    public override PictureAppearance Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        Stored stored = JsonSerializer.Deserialize<Stored>(ref reader, s_json) ?? throw new JsonException(nameof(PictureAppearance));
        imaging_appearance_octave[] octaves = MemoryMarshal.Cast<float, imaging_appearance_octave>(stored.Octaves).ToArray();
        return octaves.Length <= imaging_appearance_most_octaves && MemoryMarshal.Cast<imaging_appearance_octave, float>(octaves).Length == stored.Octaves.Length
            ? new PictureAppearance {
                Palette = stored.Colors,
                Texture = octaves.Length > 0 ? Some(new TextureStatistics(stored.Finest, toSeq(octaves))) : None,
                Width = stored.Width > 0d ? Some(UnitsNet.Length.FromMeters(stored.Width)) : None,
            }
            : throw new JsonException($"{nameof(PictureAppearance)} holds {stored.Octaves.Length} numbers for up to {imaging_appearance_most_octaves} octaves");
    }

    public override void Write(Utf8JsonWriter writer, PictureAppearance value, JsonSerializerOptions options)
        => JsonSerializer.Serialize(writer, new Stored(
            value.Palette,
            MemoryMarshal.Cast<imaging_appearance_octave, float>(value.Texture.Map(static texture => texture.Octaves.ToArray()).IfNone([])).ToArray(),
            value.Texture.Map(static texture => texture.Finest).IfNone(0f),
            value.Width.Map(static width => (double)width.Meters).IfNone(0d)), s_json);
}

public sealed record ColorDifference {
    public required float Distance { get; init; }

    public required float Stops { get; init; }

    public required Vector3 Tint { get; init; }

    public required Seq<(PaletteColor First, PaletteColor Second, float Share)> Matches { get; init; }
}

public sealed record TextureDifference {
    public required float Distance { get; init; }

    public required Option<float> Coarseness { get; init; }

    public required Option<UnitsNet.Length> ImpliedWidth { get; init; }

    public required Angle Turn { get; init; }

    public required float Contrast { get; init; }

    public required float Chroma { get; init; }

    public required float Edges { get; init; }

    public required float Direction { get; init; }

    public required float Regularity { get; init; }
}

public sealed record AppearanceDifference {
    public required float Distance { get; init; }

    public required ColorDifference Color { get; init; }

    public required Option<TextureDifference> Texture { get; init; }
}

public sealed record AppearanceSearch {
    private readonly struct Comparing(imaging_appearance_measurement query, imaging_appearance_measurement[] looks, imaging_appearance_comparison settings, imaging_appearance_difference[] found) : IAction {
        public unsafe void Invoke(int i) {
            float* workspace = stackalloc float[imaging_appearance_comparison_workspace];
            (imaging_appearance_measurement first, imaging_appearance_measurement second) = (query, looks[i]);
            found[i] = imaging_appearance_difference_of(&first, &second, settings, workspace);
        }
    }

    public static AppearanceSearch Default { get; } = new();

    [Range(0f, float.MaxValue)] public float Color { get; init; } = 1f;

    [Range(0f, float.MaxValue)] public float Texture { get; init; } = 2f;

    [Range(0f, 8f)] public float Stops { get; init; } = 1f;

    [Range(0f, 1f)] public float Tint { get; init; } = 0.15f;

    [Range(0f, 0.9f)] public float Unmatched { get; init; }

    public bool Upright { get; init; }

    public AppearanceDifference Difference(PictureAppearance first, PictureAppearance second) => Rank(first, Seq(second), identity)[0].Difference;

    public Seq<(T Item, AppearanceDifference Difference)> Rank<T>(PictureAppearance query, Seq<T> candidates, Func<T, PictureAppearance> appearance) {
        imaging_appearance_measurement first = query.Measurement;
        imaging_appearance_measurement[] looks = [.. candidates.Map(candidate => appearance(candidate).Measurement)];
        imaging_appearance_difference[] found = new imaging_appearance_difference[looks.Length];
        imaging_appearance_comparison settings = new() { stops = Stops, tint = Tint, unmatched = float.Clamp(Unmatched, 0f, 0.9f), turning = Upright ? 0u : 1u };
        ParallelHelper.For(0, looks.Length, new Comparing(first, looks, settings, found), 16);
        return toSeq(candidates.Map((candidate, index) => (Item: candidate, Difference: Explained(first, looks[index], found[index]))).OrderBy(static row => row.Difference.Distance)).Strict();
    }

    private AppearanceDifference Explained(imaging_appearance_measurement first, imaging_appearance_measurement second, imaging_appearance_difference found) {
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
                    (First: Stated(first.colors[match.Index / imaging_appearance_most_colors]), Second: Stated(second.colors[match.Index % imaging_appearance_most_colors]), Share: match.Item))).Strict(),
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

        static PaletteColor Stated(imaging_appearance_color color) => new(color.lab, color.share);
    }
}
