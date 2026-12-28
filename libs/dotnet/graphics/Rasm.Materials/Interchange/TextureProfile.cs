using System.ComponentModel;
using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using Rasm.Imaging;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Maps;
using Rasm.Traversals;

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

    [Description("Lane of the surface it stands for, where a derived one shows a stored one as it is")]
    internal (material_property Property, int Index) Stored => (Channel, Index) switch {
        ( { Property: material_property.color }, 3) => (material_property.geometry_opacity, 0),
        ( { Property: material_property.color }, var index) => (material_property.@base, index),
        ( { Derived: true, Lanes: 1 }, var index) => (Channel.Sources[0], index),
        var (channel, index) => (channel.Property, index),
    };

    internal bool Shows(material_property property) => (Channel.Property, Index) switch {
        (material_property.color, 3) => property is material_property.geometry_opacity,
        (material_property.color, _) => property is not (material_property.geometry_opacity or material_property.haze) && Channel.Sources.Exists(source => source == property),
        var (held, _) => held.Sources.Exists(source => source == property),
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

    public string FileName(string stem) => MaterialPictures.FileName(stem, Suffix);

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
    internal static FrozenSet<material_property> Haze { get; } = FrozenSet.ToFrozenSet([
        material_property.haze, material_property.haze_roughness, material_property.haze_anisotropy, material_property.haze_within, material_property.haze_lean,
    ]);

    public bool OmitUniform { get; init; }

    public static TextureProfile OpenPbr { get; } = Of("OpenPBR", FidelityTable.OpenPbr) with { OmitUniform = true };

    public static FrozenDictionary<string, TextureProfile> Listed { get; } = TextureListing.Current.Profiles.Select(static row => new TextureProfile(row.Key, row.Value)).Append(OpenPbr)
        .ToFrozenDictionary(static profile => profile.Name, StringComparer.OrdinalIgnoreCase);

    public static TextureProfile Gltf => Listed["gltf"];
    public static TextureProfile Unreal => Listed["unreal"];
    public static TextureProfile Unity => Listed["unity"];
    public static TextureProfile Separate => Listed["separate"];

    [Description("One file for each property a reader keeps. Where it keeps no haze, its one highlight takes the haze into its roughness and its direction")]
    public static TextureProfile Of(string name, FidelityTable reader) {
        bool apart = reader.Rules.Find(material_property.haze).IfNone([reader.Otherwise]).Exists(static rule => rule.Fidelity is Fidelity.Kept);
        return new(name, reader.Own.Filter(property => apart || !Haze.Contains(property))
            .Bind(property => Seen(property) switch {
                var seen when seen != property && seen.Channel.Inputs.IsEmpty => TextureFile.Of(seen).Map(file => file with { Suffix = property.Channel.Exchange }),
                var seen => TextureFile.Of(seen),
            }).Strict());

        material_property Seen(material_property property) => property switch {
            material_property.specular_roughness => apart ? material_property.resolved_roughness : material_property.joined_roughness,
            material_property.anisotropy when !apart => material_property.joined_direction,
            material_property.coat_roughness => material_property.coat_resolved_roughness,
            material_property.haze_roughness => material_property.haze_resolved_roughness,
            material_property.slope => material_property.geometry_normal,
            material_property.coat_slope => material_property.geometry_coat_normal,
            _ => property,
        };
    }

    public Seq<material_property> Properties => Files.Bind(static file => file.Channels.Map(static lane => lane.Channel.Property)).Distinct().Strict();

    internal bool States(material_property property, int index) => Files.Exists(file => file.Channels.Exists(lane => lane.Address == (int)property + index));

    internal bool Joins => Files.Exists(static file => file.Channels.Exists(static lane => lane.Channel.Property is material_property.joined_roughness or material_property.joined_direction));

    [Description("The surface is moved once, to the top of the coat")]
    internal bool Raises => States(material_property.height, 0) && !States(material_property.coat_height, 0);

    [Description("A property another one takes in, as one color stands for body and metal, or one highlight for the haze too")]
    internal bool Shares(material_property property) => Haze.Contains(property) ? !States(property, 0)
        : property is material_property.@base or material_property.conductor && Properties.Exists(static held => held is material_property.color);

    [Description("What these files keep of a material, and why they lose the rest")]
    public FidelityTable Losses => new($"{Name} textures", FidelityTable.Textures.Otherwise, toHashMap(material_texel.Stored.Map(channel => (channel.Property, Rules(channel)))));

    private Seq<FidelityRule> Rules(MaterialChannel channel) {
        material_property property = channel.Property is material_property.coat_height && Raises ? material_property.height : channel.Property;
        Seq<TextureLane> shown = Files.Bind(static file => file.Channels).Filter(lane => lane.Shows(property)).Strict();
        FidelityRule part = new(Fidelity.Approximated) {
            As = string.Join(", ", Files.Filter(file => file.Channels.Exists(lane => lane.Shows(property))).Map(static file => file.Suffix)), Reason = "The files hold a part of it",
        };
        uint kept = toSeq(Enumerable.Range(0, channel.Lanes)).Filter(lane => States(property, lane) || shown.Exists(static held => held.Channel.Derived)).Fold(0u, static (lanes, lane) => lanes | (1u << lane));
        Seq<FidelityRule> shared = FidelityTable.Textures.Rules.Find(channel.Property).IfNone([]).Map(rule => rule with { As = part.As });
        return (shown.IsEmpty, channel.Property) switch {
            (true, _) => [],
            (_, material_property.height) when Raises => shared,
            (_, material_property.emission) when !States(property, 3) => shared,
            _ when Shares(channel.Property) => shared,
            _ when channel.Least is float.MinValue || channel.Most is float.MaxValue => (part with { When = FidelityCondition.Endless, Reason = "Where there is none, the picture holds the farthest it knows" })
                .Cons(FidelityRule.Of(channel, kept, 0u, part)),
            _ => FidelityRule.Of(channel, kept, 0u, part),
        };
    }

    internal Fin<TextureProfile> Validated
        => from unique in Fault.Unless(Files.Map(static file => file.Suffix).ToFrozenSet(StringComparer.OrdinalIgnoreCase).Count == Files.Count, ImagingReason.Repeated, Name)
           from files in Files.Traverse(static file => file.Validated).As()
           select this;
}

// --- [LISTING]

[JsonUnmappedMemberHandling(JsonUnmappedMemberHandling.Skip)]
internal sealed record TextureKind(Seq<string> Names, Seq<TextureLane> Channels) {
    public Seq<string> FinalLetters { get; init; }
    public bool Color { get; init; }
    public Seq<TextureLane> Assumed { get; init; }
}

[JsonUnmappedMemberHandling(JsonUnmappedMemberHandling.Skip)]
internal sealed record TextureListing(
    ImmutableDictionary<string, Seq<TextureFile>> Profiles, ImmutableDictionary<string, TextureKind> FileNames, ImmutableDictionary<string, TextureLane> PackedLetters) {
    internal static JsonSerializerOptions Json { get; } = new(JsonSerializerOptions.Strict) {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower, IgnoreReadOnlyProperties = true,
        TypeInfoResolver = JsonTypeInfoResolver.Combine(LanguageExtJson.Instance, new DefaultJsonTypeInfoResolver()),
    };

    internal static TextureListing Current { get; } = JsonSerializer.Deserialize<TextureListing>(MaterialListing.Source.Span, Json) ?? throw new JsonException(nameof(TextureListing));
}
