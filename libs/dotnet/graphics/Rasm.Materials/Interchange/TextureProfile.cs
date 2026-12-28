using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;
using Rasm.Imaging;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Maps;

namespace Rasm.Materials.Interchange;

// --- [TYPES] ---------------------------------------------------------------------------

[ObjectFactory<string>(UseForSerialization = SerializationFrameworks.SystemTextJson)]
[ValidationError<Fault<ImagingReason>>]
public sealed partial record TextureLane(MaterialChannel Channel, int Index = 0, bool Inverted = false) : IConvertible<string> {
    public Option<LevelRange> Range { get; init; }

    public static Fault<ImagingReason>? Validate(string? value, IFormatProvider? provider, out TextureLane? item) {
        (Fault<ImagingReason>? rejection, item) = Fault.Validate(value, Of, ImagingReason.Malformed);
        return rejection;
    }

    public static Fin<TextureLane> Of(string address) {
        (string channel, bool inverted) = address switch { ['-', .. var rest] => (rest, true), _ => (address, false) };
        return channel.Split('.') switch {
            [var name] => Found(name, 0),
            [var name, var lane] when int.TryParse(lane, NumberStyles.None, CultureInfo.InvariantCulture, out int index) => Found(name, index),
            _ => Fault.Of(ImagingReason.Malformed, address),
        };

        Fin<TextureLane> Found(string name, int index)
            => MaterialListing.Channel(name).ToFin(Fault.Of(ImagingReason.Missing, name))
                .Bind(found => Fault.Unless(index < found.Lanes, ImagingReason.Range, address).Map(_ => new TextureLane(found, index, inverted)));
    }

    public string ToValue() => string.Create(CultureInfo.InvariantCulture, $"{(Inverted ? "-" : "")}{Channel.Exchange}.{Index}");

    internal (material_property Property, int Index) Stored => (Channel.Property, Index) switch {
        (material_property.color, 3) => (material_property.geometry_opacity, 0),
        (material_property.color, var index) => (material_property.@base, index),
        (material_property.resolved_roughness, var index) => (material_property.specular_roughness, index),
        (material_property.coat_resolved_roughness, var index) => (material_property.coat_roughness, index),
        (material_property.haze_resolved_roughness, var index) => (material_property.haze_roughness, index),
        (material_property.joined_roughness, var index) => (material_property.specular_roughness, index),
        var held => held,
    };

    internal int Address => (int)Stored.Property + Stored.Index;

    internal Option<LevelRange> Limits(bool color)
        => Range || (Channel.Color, Channel.Least > float.MinValue && Channel.Most < float.MaxValue) switch {
            (true, true) => Some(new LevelRange(0f, 1f)),
            (true, false) when color && Index < 3 => Some(new LevelRange(0f, 1f)),
            (false, true) => Some(new LevelRange(Channel.Least, Channel.Most)),
            _ => Option<LevelRange>.None,
        };
}

public sealed record TextureFile(string Suffix, Seq<TextureLane> Channels) {
    public bool Color { get; init; }
    public OutputDepth Depth { get; init; } = OutputDepth.UInt8;

    public string FileName(string stem) => $"{stem}_{Suffix}{ImageFormat.Png.Extension}";

    public static Seq<string> Suffixes(string path) {
        string[] parts = Path.GetFileNameWithoutExtension(path).Split(['_', '-', ' ', '.'], StringSplitOptions.RemoveEmptyEntries);
        return toSeq(parts).Map((_, index) => string.Concat(parts.Skip(index).TakeWhile(static part => !char.IsAsciiDigit(part[0])))).Filter(static name => name.Length > 0);
    }

    public static Seq<TextureFile> Of(material_property property) {
        MaterialChannel channel = property.Channel;
        Seq<TextureLane> lanes = toSeq(Enumerable.Range(0, channel.Lanes)).Map(index => new TextureLane(channel, index)).Strict();
        return channel is { Color: true, Lanes: 4 }
            ? [new(channel.Exchange, lanes.Take(3).Strict()) { Color = true, Depth = OutputDepth.UInt16 }, Weight(lanes[3]) with { Depth = OutputDepth.UInt16 }]
            : [new(channel.Exchange, lanes) { Color = channel.Color, Depth = OutputDepth.UInt16 }];

        TextureFile Weight(TextureLane lane)
            => toSeq(MaterialListing.Current.Channels).Find(part => part.Lanes is 1 && (int)part.Property == lane.Address)
                .Match(Some: static part => new TextureFile(part.Exchange, [new TextureLane(part)]),
                    None: () => new TextureFile(channel.Inputs.At(1).IfNone($"{channel.Exchange}_weight"), [lane]));
    }

    internal Fin<TextureFile> Validated
        => Fault.Unless(Channels.Count is >= 1 and <= 4 && (!Color || Channels.Count >= 3) && ImageFormat.Png.Depths.Exists(depth => depth == Depth), ImagingReason.Unsupported, Suffix).Map(_ => this);
}

public sealed record TextureProfile(string Name, Seq<TextureFile> Files) {
    private static readonly FrozenDictionary<material_property, material_property> s_seen = new (material_property Held, material_property Seen)[] {
        (material_property.specular_roughness, material_property.resolved_roughness), (material_property.coat_roughness, material_property.coat_resolved_roughness),
        (material_property.haze_roughness, material_property.haze_resolved_roughness), (material_property.slope, material_property.geometry_normal),
        (material_property.coat_slope, material_property.geometry_coat_normal),
    }.ToFrozenDictionary(static row => row.Held, static row => row.Seen);

    public bool OmitUniform { get; init; }

    public static TextureProfile OpenPbr { get; } = new("OpenPBR", material_texel.Stored.Map(static channel => channel.Property).Filter(FidelityTable.OpenPbr.States)
        .Filter(static property => property is not (material_property.slope_variance or material_property.slope_covariance or material_property.coat_slope_variance
            or material_property.coat_slope_covariance or material_property.coat_thickness))
        .Bind(static property => s_seen.TryGetValue(property, out material_property seen)
            ? TextureFile.Of(seen).Map(file => seen.Channel.Inputs.IsEmpty ? file with { Suffix = property.Channel.Exchange } : file)
            : TextureFile.Of(property)).Strict()) { OmitUniform = true };

    public static FrozenDictionary<string, TextureProfile> Listed { get; } = TextureListing.Current.Profiles.Select(static row => new TextureProfile(row.Key, row.Value)).Append(OpenPbr)
        .ToFrozenDictionary(static profile => profile.Name, StringComparer.OrdinalIgnoreCase);

    public static TextureProfile Gltf => Listed["gltf"];
    public static TextureProfile Unreal => Listed["unreal"];
    public static TextureProfile Unity => Listed["unity"];
    public static TextureProfile Separate => Listed["separate"];

    public Seq<material_property> Properties => Files.Bind(static file => file.Channels.Map(static lane => lane.Channel.Property)).Distinct().Strict();

    internal bool States(material_property property, int index) => Files.Exists(file => file.Channels.Exists(lane => lane.Address == (int)property + index));

    internal Fin<TextureProfile> Validated
        => from unique in Fault.Unless(Files.Map(static file => file.Suffix).ToFrozenSet(StringComparer.OrdinalIgnoreCase).Count == Files.Count, ImagingReason.Repeated, Name)
           from files in Files.Traverse(static file => file.Validated).As()
           select this;
}

// --- [LISTING]

internal sealed record TextureKind(Seq<string> Names, Seq<TextureLane> Channels) {
    public Option<string> Letter { get; init; }
    public bool Color { get; init; }
    public Seq<TextureLane> Assumed { get; init; }
}

[JsonUnmappedMemberHandling(JsonUnmappedMemberHandling.Skip)]
internal sealed record TextureListing(
    ImmutableDictionary<string, Seq<TextureFile>> Profiles, ImmutableDictionary<string, TextureKind> FileNames, ImmutableDictionary<char, TextureLane> PackedLetters) {
    internal static JsonSerializerOptions Json { get; } = new(JsonSerializerOptions.Strict) {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower, IgnoreReadOnlyProperties = true,
        Converters = { new OptionConverterFactory(), new SeqConverterFactory() },
    };

    internal static TextureListing Current { get; } = JsonSerializer.Deserialize<TextureListing>(MaterialListing.Source.Span, Json) ?? throw new JsonException(nameof(TextureListing));
}
