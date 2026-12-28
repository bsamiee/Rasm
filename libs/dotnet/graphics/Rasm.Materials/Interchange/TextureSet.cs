using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
using System.IO.Compression;
using System.Numerics;
using System.Runtime.Intrinsics;
using System.Text.Json;
using Rasm.Imaging;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials.Maps;
using Rasm.Storage.Files;
using Rasm.Traversals;
using static Rasm.Imaging.Shading.ShadingTypes;
using static Rasm.Materials.MaterialTypes;

namespace Rasm.Materials.Interchange;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("One number of a property, as a channel of a picture holds it")]
[ObjectFactory<string>(UseForSerialization = SerializationFrameworks.SystemTextJson)]
[ValidationError<Fault<ImagingReason>>]
public sealed partial record TextureLane(MaterialProperty Property, int Index = 0, bool Inverted = false) : IConvertible<string> {
    [Description("What black and white stand for, where they are not the limits of the property")]
    public Option<LevelRange> Range { get; init; }

    internal MaterialChannel Channel => Property.Channel;

    public static Fault<ImagingReason>? Validate(string? value, IFormatProvider? provider, out TextureLane? item) {
        (Fault<ImagingReason>? rejection, item) = Fault.Validate(value, Of, ImagingReason.Malformed);
        return rejection;
    }

    [Description("As a file names it: color.0, visibility or -joined_roughness")]
    public static Fin<TextureLane> Of(string address) {
        (string channel, bool inverted) = address switch { ['-', .. var rest] => (rest, true), _ => (address, false) };
        return channel.Split('.') switch {
            [var name] => Found(name, 0),
            [var name, var lane] when int.TryParse(lane, NumberStyles.None, CultureInfo.InvariantCulture, out int index) => Found(name, index),
            _ => Fault.Of(ImagingReason.Malformed, address),
        };

        Fin<TextureLane> Found(string name, int index)
            => MaterialListing.Channel(name).ToFin(Fault.Of(ImagingReason.Missing, name))
                .Bind(found => Fault.Unless(index < found.Lanes, ImagingReason.Range, address).Map(_ => new TextureLane(found.Property, index, inverted)));
    }

    public string ToValue() => string.Create(CultureInfo.InvariantCulture, $"{(Inverted ? "-" : "")}{Channel.Exchange}.{Index}");

    [Description("Lane of the surface it stands for, where a derived one shows a stored one as it is")]
    internal (MaterialProperty Property, int Index) Stored => (Property, Index) switch {
        (MaterialProperty.Color, 3) => (MaterialProperty.GeometryOpacity, 0),
        (MaterialProperty.Color, _) => (MaterialProperty.Base, Index),
        _ => Channel is { Derived: true, Lanes: 1 } ? (Channel.Sources[0], Index) : (Property, Index),
    };

    internal bool Shows(MaterialProperty property) => (Property, Index) switch {
        (MaterialProperty.Color, 3) => property is MaterialProperty.GeometryOpacity,
        (MaterialProperty.Color, _) => property is not (MaterialProperty.GeometryOpacity or MaterialProperty.Haze) && Channel.Sources.Exists(source => source == property),
        _ => Property.Sources.Exists(source => source == property),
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

[Description("One picture of a set, named by its suffix, with one to four lanes")]
public sealed record TextureFile(string Suffix, Seq<TextureLane> Channels) {
    [Description("Stored as sRGB, as programs expect of what a person sees")]
    public bool Color { get; init; }

    public OutputDepth Depth { get; init; } = OutputDepth.UInt8;

    [Description("What the end of a file name could say it is, the longest first")]
    public static Seq<string> Suffixes(string path) {
        string[] parts = Path.GetFileNameWithoutExtension(path).Split(['_', '-', ' ', '.'], StringSplitOptions.RemoveEmptyEntries);
        return toSeq(parts).Map((_, index) => string.Concat(parts.Skip(index).TakeWhile(static part => !char.IsAsciiDigit(part[0])))).Filter(static name => name.Length > 0);
    }

    [Description("A property by itself, a color apart from its weight")]
    public static Seq<TextureFile> Of(MaterialProperty property) {
        MaterialChannel channel = property.Channel;
        Seq<TextureLane> lanes = toSeq(Enumerable.Range(0, channel.Lanes)).Map(index => new TextureLane(property, index)).Strict();
        return channel is { Color: true, Lanes: 4 }
            ? [new(channel.Exchange, lanes.Take(3).Strict()) { Color = true, Depth = OutputDepth.UInt16 }, Weight(lanes[3]) with { Depth = OutputDepth.UInt16 }]
            : [new(channel.Exchange, lanes) { Color = channel.Color, Depth = OutputDepth.UInt16 }];

        TextureFile Weight(TextureLane lane)
            => toSeq(MaterialListing.Current.Channels).Find(part => part.Lanes is 1 && (int)part.Property == lane.Address)
                .Match(Some: static part => new TextureFile(part.Exchange, [new TextureLane(part.Property)]),
                    None: () => new TextureFile(channel.Inputs.At(1).IfNone($"{channel.Exchange}_weight"), [lane]));
    }

    internal PackedPicture Packed(MaterialMaps maps, Seq<MaterialProperty> sources, Func<material_texel, material_texel> folded, Seq<LevelRange> ranges) {
        ImmutableArray<(MaterialProperty Property, int Index, float Gain, float Offset)> lanes = [.. Channels.Map((lane, index) => {
            (float low, float high) = ranges[index];
            float gain = high > low ? (lane.Inverted ? -1f : 1f) / (high - low) : 0f;
            return (lane.Property, lane.Index, gain, (lane.Inverted ? 1f : 0f) - (low * gain));
        })];
        return new(Suffix, maps, sources, texel => Values(folded(texel)), Each(static lane => lane.Gain, 0f), Each(static lane => lane.Offset, 1f)) { Color = Color, Alpha = lanes.Length is 4, Depth = Depth };

        Vector4 Each(Func<(MaterialProperty Property, int Index, float Gain, float Offset), float> read, float last) => new(read(At(0)), read(At(1)), read(At(2)), lanes.Length is 4 ? read(lanes[3]) : last);

        (MaterialProperty Property, int Index, float Gain, float Offset) At(int index) => lanes[int.Min(index, lanes.Length - 1)];

        Vector4 Values(material_texel texel) {
            return new(Value(0), Value(1), Value(2), lanes.Length is 4 ? Value(3) : 1f);

            float Value(int index) => texel.Values(At(index).Property)[At(index).Index];
        }
    }
}

[Description("A folder or an archive of pictures, packed as a program expects them")]
public sealed record TextureSet([property: Description("Whose way of packing it is")] string Profile, Seq<TextureFile> Textures) : MaterialFormat {
    private const string LayoutField = "material:texture";
    private const string RangePrefix = "material:";
    private static readonly string s_luminance = $"{RangePrefix}{MaterialProperty.Emission.Channel.Inputs[1]}";

    private static readonly FrozenSet<MaterialProperty> s_seen = FrozenSet.ToFrozenSet([
        .. SurfacePicture.Substrate, .. SurfacePicture.Highlight, MaterialProperty.Specular, MaterialProperty.SpecularIor, MaterialProperty.Slope, MaterialProperty.CoatSlope,
    ]);

    public TextureSet() : this(Separate.Profile, Separate.Textures) { }

    [Description("Leaves out the pictures that would be the same everywhere, whose number the others state. Those that take a glaze or light from inside in are always written")]
    public bool OmitUniform { get; init; }

    [Description("Width of a repeat, for pictures that state none")]
    public Option<UnitsNet.Length> Width { get; init; }

    [Description("Height from black to white, for pictures that state none, negative where black is high")]
    public Option<UnitsNet.Length> Relief { get; init; }

    public override string Name => $"Texture set, {Profile}";

    public override Seq<string> Extensions => [".zip"];

    public override Seq<MaterialProperty> Properties => (Textures.Bind(static file => file.Channels.Bind(static lane => lane.Property.Sources)) + (Has(MaterialProperty.Color) ? toSeq(s_seen) : [])).Distinct().Strict();

    // --- [PROFILES]

    public static TextureSet OpenPbr { get; } = Of("OpenPBR", FidelityTable.OpenPbr.Own) with { OmitUniform = true };

    public static FrozenDictionary<string, TextureSet> Profiles { get; } = FormatListing.Current.Profiles.Select(static row => new TextureSet(row.Key, row.Value)).Append(OpenPbr)
        .ToFrozenDictionary(static set => set.Profile, StringComparer.OrdinalIgnoreCase);

    public static TextureSet Gltf => Profiles["gltf"];
    public static TextureSet Unreal => Profiles["unreal"];
    public static TextureSet Unity => Profiles["unity"];
    public static TextureSet Separate => Profiles["separate"];

    [Description("One picture for each property. Without a haze among them, one highlight takes it into its roughness and its direction")]
    public static TextureSet Of(string profile, params Seq<MaterialProperty> properties) {
        bool apart = properties.Exists(static property => property is MaterialProperty.Haze);
        return new(profile, properties.Filter(property => apart || property.Owner is not MaterialProperty.Haze)
            .Bind(property => Seen(property) switch {
                var seen when seen != property && seen.Channel.Inputs.IsEmpty => TextureFile.Of(seen).Map(file => file with { Suffix = property.Exchange }),
                var seen => TextureFile.Of(seen),
            }).Strict());

        MaterialProperty Seen(MaterialProperty property) => property switch {
            MaterialProperty.SpecularRoughness => apart ? MaterialProperty.ResolvedRoughness : MaterialProperty.JoinedRoughness,
            MaterialProperty.Anisotropy when !apart => MaterialProperty.JoinedDirection,
            MaterialProperty.CoatRoughness => MaterialProperty.CoatResolvedRoughness,
            MaterialProperty.HazeRoughness => MaterialProperty.HazeResolvedRoughness,
            MaterialProperty.Slope => MaterialProperty.GeometryNormal,
            MaterialProperty.CoatSlope => MaterialProperty.GeometryCoatNormal,
            _ => property,
        };
    }

    internal Fin<Unit> Validated
        => from unique in Fault.Unless(Textures.Map(static file => file.Suffix).ToFrozenSet(StringComparer.OrdinalIgnoreCase).Count == Textures.Count, ImagingReason.Repeated, Profile)
           from files in Textures.Traverse(static file => Fault.Unless(file.Channels.Count is >= 1 and <= 4 && (!file.Color || file.Channels.Count >= 3)
               && ImageFormat.Png.Depths.Exists(depth => depth == file.Depth), ImagingReason.Unsupported, file.Suffix)).As()
           select unit;

    // --- [CONTENT]

    internal bool Has(MaterialProperty property) => Textures.Exists(file => file.Channels.Exists(lane => lane.Property == property));

    internal bool States(MaterialProperty property, int index) => Textures.Exists(file => file.Channels.Exists(lane => lane.Address == (int)property + index));

    internal bool Joins => Has(MaterialProperty.JoinedRoughness) || Has(MaterialProperty.JoinedDirection);

    [Description("The surface is moved once, to the top of the coat")]
    private bool Raises => States(MaterialProperty.Height, 0) && !States(MaterialProperty.CoatHeight, 0);

    [Description("Without a picture of its own, and taken into those of the color, the roughness and the normal, as a colored glaze over red clay")]
    private bool Sinks(MaterialProperty weight)
        => weight is MaterialProperty.Coat or MaterialProperty.Subsurface or MaterialProperty.Transmission && Has(MaterialProperty.Color) && !States(weight, 0) && !States(weight, 3);

    private static bool Sees(TextureLane lane) => lane.Property.Sources.Exists(static source => source is MaterialProperty.Base or MaterialProperty.SpecularRoughness or MaterialProperty.Slope);

    [Description("A property another one takes in, as one color stands for body and metal, or one highlight for the haze too")]
    internal bool Shares(MaterialProperty property) => property.Owner is MaterialProperty.Haze ? !States(property, 0)
        : property is MaterialProperty.Base or MaterialProperty.Conductor && Has(MaterialProperty.Color);

    // --- [LOSSES]

    public override Fin<Seq<PropertyFidelity>> Fidelity(MaterialMaps maps)
        => new FidelityTable(Name, FidelityTable.Textures.Otherwise, toHashMap(material_texel.Properties.Map(property => (property, Rules(property))))).Of(maps);

    private Seq<PropertyFidelity> Rules(MaterialProperty stored) {
        MaterialProperty property = stored is MaterialProperty.CoatHeight && Raises ? MaterialProperty.Height : stored;
        Seq<TextureLane> shown = Textures.Bind(static file => file.Channels).Filter(lane => lane.Shows(property)).Strict();
        PropertyFidelity part = new(Interchange.Fidelity.Approximated) { As = Named(lane => lane.Shows(property)), Reason = "The files hold a part of it" };
        uint kept = toSeq(Enumerable.Range(0, stored.Lanes)).Filter(lane => States(property, lane) || shown.Exists(static held => held.Channel.Derived)).Fold(0u, static (lanes, lane) => lanes | (1u << lane));
        Seq<PropertyFidelity> shared = FidelityTable.Textures.Rules.Find(stored).IfNone([]).Map(rule => rule with { As = part.As });
        return (shown.IsEmpty, stored) switch {
            (true, _) when Sinks(property.Owner) && s_seen.Contains(property) => [part with { As = Named(Sees), Reason = "It has no file of its own, so the pictures of the color, the roughness and the normal take it in" }],
            (true, _) => [],
            (_, MaterialProperty.Height) when Raises => shared,
            (_, MaterialProperty.Emission) when !States(property, 3) => shared,
            _ when Shares(stored) => shared,
            _ when stored.Channel is { Least: float.MinValue } or { Most: float.MaxValue } => (part with { When = FidelityCondition.Endless, Reason = "Where there is none, the picture holds the farthest it knows" })
                .Cons(PropertyFidelity.Rules(stored, kept, 0u, part)),
            _ => PropertyFidelity.Rules(stored, kept, 0u, part),
        };

        string Named(Func<TextureLane, bool> holds) => string.Join(", ", Textures.Filter(file => file.Channels.Exists(holds)).Map(static file => file.Suffix));
    }

    // --- [WRITING]

    public override IO<Seq<(string Name, BlobSource Source)>> Files(MaterialMaps maps, string file)
        => IO.lift(() => from valid in Validated
                         from stored in maps.Stored
                         let pictures = Pictures(stored)
                         select Holds(file)
                             ? Seq((file, (BlobSource)new BlobSource.Writer(stream => Archived(stream, Path.GetFileNameWithoutExtension(file), pictures))))
                             : pictures.Map(picture => ($"{file}/{PackedPicture.FileName(file, picture.Suffix)}", (BlobSource)new BlobSource.Writer(picture.Write))).Strict());

    private static IO<Unit> Archived(Stream stream, string stem, Seq<PackedPicture> pictures)
        => use(() => new ZipArchive(stream, ZipArchiveMode.Create, leaveOpen: true)).Bind(archive => pictures.IterM(picture =>
            use(() => archive.CreateEntry(PackedPicture.FileName(stem, picture.Suffix), CompressionLevel.NoCompression).Open()).Bind(picture.Write).Bracket())).Bracket();

    private Seq<PackedPicture> Pictures(MaterialMaps maps) {
        bool raised = maps.States(MaterialProperty.CoatHeight) && Raises;
        LaneRange light = maps.Range(MaterialProperty.Emission);
        Option<float> white = Some(light.Most.W).Filter(_ => maps.States(MaterialProperty.Emission) && !States(MaterialProperty.Emission, 3) && States(MaterialProperty.Emission, 0));
        (Seq<MaterialProperty> sunk, Seq<MaterialProperty> apart) = Seq(MaterialProperty.Coat, MaterialProperty.Subsurface, MaterialProperty.Transmission).Partition(Sinks);
        bool takes = sunk.Exists(weight => maps.Reaches(weight, 3));
        Seq<TextureFile> needed = Textures.Filter(file => file.Channels.Exists(lane => (takes && Sees(lane)) || Sources(lane).Exists(source => OmitUniform ? maps.Varies(source) : maps.States(source)))).Strict();
        Seq<(MaterialChannel Channel, int Lane, float Value)> stated = MaterialExr.Constants(maps)
            .Filter(row => row.Channel.Property.Owner is var owner && !(Joins && owner is MaterialProperty.Haze) && !(takes && sunk.Exists(weight => weight == owner))).Strict();
        Map<string, string> fields = white.Fold(MaterialExr.Fields(maps, stated), static (held, level) => held.AddOrUpdate(s_luminance, level.ToString("R", CultureInfo.InvariantCulture)));
        return (needed.IsEmpty ? Textures.Take(1) : needed).Map(file => {
            Seq<LevelRange> ranges = file.Channels.Map((lane, index) => lane.Limits(file.Color && index < 3).IfNone(() => Reached(lane))).Strict();
            return file.Packed(maps, file.Channels.Bind(Sources).Distinct().Strict(), Folded, ranges) with {
                Metadata = FileMetadata.Empty with {
                    Fields = fields.AddOrUpdate(LayoutField, JsonSerializer.Serialize(file, FormatListing.Json)).AddOrUpdateRange(file.Channels.Map((lane, index) =>
                        (RangeField(lane), string.Create(CultureInfo.InvariantCulture, $"[{ranges[index].Low}, {ranges[index].High}]")))),
                },
            };
        }).Strict();

        Seq<MaterialProperty> Sources(TextureLane lane)
            => lane.Property.Sources + (raised && lane.Property is MaterialProperty.Height ? Seq(MaterialProperty.CoatHeight) : []) + (takes && Sees(lane) ? toSeq(s_seen) : []);

        LevelRange Reached(TextureLane lane) {
            LaneRange range = maps.Bounded(raised && lane.Property is MaterialProperty.Height ? MaterialProperty.CoatHeight : lane.Property);
            return float.IsNaN(range.Least[lane.Index]) ? new LevelRange(0f, 0f) : new LevelRange(range.Least[lane.Index], range.Most[lane.Index]);
        }

        material_texel Folded(material_texel texel) {
            Vector4 emission = texel.surface.emission.AsVector4();
            material_texel lit = texel with {
                height = raised ? texel.coat_height : texel.height,
                surface = texel.surface with { emission = white.Map(level => MaterialX.Dimmed(emission, level)).IfNone(emission).AsVector128() },
            };
            return takes ? Taken(apart.Fold(lit, static (held, weight) => held.With(weight, material_texel.Unformed.Values(weight)))) : lit;
        }
    }

    [Description("The coat's highlight and slope count by its share of what the surface reflects head on")]
    private material_texel Taken(material_texel texel) {
        metal_surface_properties own = texel.surface;
        material_exchange seen = material_exchanged(texel);
        float over = own.coat[3] * surface_index_reflect(own.coat_ior);
        float share = over > 0f ? over / (over + SurfaceModel.Largest(Vector3.Lerp(seen.reflectance, seen.metal, seen.metalness))) : 0f;
        material_highlight one = material_highlight_joined(Joins ? own.Highlight : own.Core, own.Coat, share);
        return texel with {
            surface = own with {
                @base = new Vector4(seen.body, 1f).AsVector128(),
                conductor = new Vector4(seen.metal, seen.metalness).AsVector128(),
                conductor_weight = 1f,
                roughness = one.roughness,
                anisotropy = Vector64.Create(one.moment.X, one.moment.Y),
                haze = Joins ? material_texel.Unformed.surface.haze : own.haze,
                haze_within = 0f,
            },
            slope = Vector2.Lerp(texel.slope, texel.coat_slope, share),
            slope_variance = float.Lerp(texel.slope_variance, texel.coat_slope_variance, share),
        };
    }

    // --- [READING]

    public override IO<Seq<MaterialImport>> Read(string path)
        => from files in IO.lift(() => Directory.Exists(path)
               ? toSeq(Directory.EnumerateFiles(path, "*", new EnumerationOptions { RecurseSubdirectories = true, MaxRecursionDepth = 2 })).Strict() : Seq(path))
           from matches in Match(files)
           from read in Read(matches)
           select read;

    [Description("What each picture is and of which material, from what it states, its name or its pixels. Correct a row before reading them")]
    public static IO<Seq<TextureMatch>> Match(Seq<string> files) => TextureMatch.Of(files);

    public IO<Seq<MaterialImport>> Read(Seq<TextureMatch> matches)
        => from read in toSeq(matches.GroupBy(static match => match.Material, StringComparer.OrdinalIgnoreCase)).MapM(files => Read(files.Key, TextureMatch.Chosen(toSeq(files).Strict())))
           let found = read.Somes().Strict()
           from any in IO.lift(Fault.Unless(!found.IsEmpty, ImagingReason.Missing, string.Join(", ", matches.Map(static match => match.Label))))
           select found;

    private IO<Option<MaterialImport>> Read(string name, (Seq<TextureMatch> Kept, Seq<TextureMatch> Left) files)
        => files.Kept.IsEmpty ? IO.pure(Option<MaterialImport>.None)
            : from pictures in files.Kept.MapM(static match => match.Opened)
              from read in IO.lift(() => Assembled(pictures))
              let flat = pictures.Filter(picture => picture.Match.Holds(MaterialProperty.Height) && !read.Maps.States(MaterialProperty.Height)).Map(static picture => picture.Match)
              select Some(new MaterialImport(name, read.Maps, (files.Left + flat).Map(static match => match.Label).Strict()) { AssumedWidth = read.Assumed });

    private Fin<(MaterialMaps Maps, Option<UnitsNet.Length> Assumed)> Assembled(Seq<TexturePicture> pictures) {
        PixelFrame largest = pictures.Map(static picture => picture.Values).Fold(pictures[0].Values, static (held, next) => (long)next.Size.Width * next.Size.Height > (long)held.Size.Width * held.Size.Height ? next : held);
        Map<string, string> fields = pictures.Fold(Map<string, string>(), static (held, picture) => held.AddOrUpdateRange(picture.Match.Metadata.Fields.ToSeq()));
        return from description in MaterialExr.Read(fields.Filter(static (key, value) => key is not LayoutField && !string.Equals(key, s_luminance, StringComparison.Ordinal)
                   && !(key.StartsWith(RangePrefix, StringComparison.Ordinal) && Span(value).IsSome)))
               let share = Relief.IsSome || pictures.Exists(static picture => picture.Match.IsStated && picture.Match.Holds(MaterialProperty.Height)) ? Option<float>.None : PictureReading.Relief(pictures)
               let stated = Width || description.Pitch.Map(pitch => pitch * largest.Extent.Width)
               let assumed = share.Filter(_ => stated.IsNone).Map(static _ => UnitsNet.Length.FromMeters(1d))
               let width = stated || assumed
               let relief = Relief.Map(static height => Raised((float)height.Meters)) || share.Bind(ratio => width.Map(across => Raised(ratio * (float)across.Meters)))
               let edges = (description.Across.IfNone(WrapMode.Periodic), description.Down.IfNone(WrapMode.Periodic))
               let parts = toSeq(pictures.Bind(picture => picture.Parts(largest.Size, edges, relief)).OrderBy(static part => part.Cut).DistinctBy(static part => part.Lane.Address)).Strict()
               from laid in Formed(parts, description, fields.Find(s_luminance).Bind(MaterialExpression.Parsed).Map(static value => value.X), largest)
               select laid.Placement is MapPlacement.Tile tile ? (laid with { Placement = tile with { Width = width } }, assumed) : (laid, Option<UnitsNet.Length>.None);

        static LevelRange Raised(float height) => height < 0f ? new LevelRange(-height, 0f) : new LevelRange(0f, height);
    }

    private static Fin<MaterialMaps> Formed(Seq<TexturePart> parts, MaterialExr.Description description, Option<float> luminance, PixelFrame shape) {
        MaterialValues stated = description.Values;
        bool Gives(MaterialProperty property, int index) => parts.Exists(part => part.Lane.Address == (int)property + index);
        bool metallic = stated.Includes(MaterialProperty.BaseMetalness) || Gives(MaterialProperty.BaseMetalness, 0);
        bool divided = !metallic && Gives(MaterialProperty.Base, 0) && Gives(MaterialProperty.Specular, 0);
        ImmutableArray<(MaterialProperty Property, Vector4 Absent, ImmutableArray<TexturePart> Parts, Option<Derivation> Derived)> given = [
            .. parts.GroupBy(static part => part.Lane.Property).OrderBy(static group => group.Key)
                .Select(group => (group.Key, Absent(group.Key), group.ToImmutableArray(), Optional(MaterialTexels.Derivations.GetValueOrDefault(group.Key)))),
        ];
        Seq<MaterialProperty> written = [
            .. toSeq(given).Bind(row => row.Derived.Match(Some: derived => derived.Inverse.Map(static inverse => inverse.Property).Filter(Lands), None: () => Seq(row.Property)))
                .Filter(property => !(divided && property is MaterialProperty.Specular) && !(metallic && Gives(MaterialProperty.Base, 0) && property is MaterialProperty.BaseMetalness)),
            .. divided ? Seq(MaterialProperty.Conductor) : [],
        ];
        return MaterialMaps.Of(shape.Extent, shape.Window, written, Texel).Bind(maps => description.Completed(maps, written));

        bool Lands(MaterialProperty property) => property switch {
            MaterialProperty.Conductor => metallic,
            MaterialProperty.GeometryOpacity => parts.Exists(static part => part.Lane is { Property: MaterialProperty.Color, Index: 3 }),
            _ => true,
        };

        Vector4 Absent(MaterialProperty property) => property.Channel switch {
            { Property: MaterialProperty.Emission } => stated.Texel.Values(property) with { W = luminance.IfNone(1f) },
            { Color: true, Lanes: 4 } when property.Channel.Derived || !stated.Includes(property) => stated.Texel.Values(property) with { W = 1f },
            _ => stated.Texel.Values(property),
        };

        material_texel Texel(int index) {
            material_texel texel = stated.Texel;
            foreach ((MaterialProperty property, Vector4 absent, ImmutableArray<TexturePart> lanes, Option<Derivation> derived) in given) {
                Vector4 value = lanes.Aggregate(absent, (held, part) => held.WithElement(part.Lane.Index, part.At(index)));
                texel = derived.Match(
                    Some: found => found.Inverse.Filter(row => Lands(row.Property)).Fold(texel, (held, row) => held.With(row.Property, row.Value(held, value))),
                    None: () => texel.With(property, value));
            }

            return divided ? Parted(texel) : texel;
        }

        static material_texel Parted(material_texel texel) {
            (Vector3 color, float metalness) = SurfaceModel.Divided(texel.surface.@base.AsVector3(), texel.surface.specular.AsVector3());
            return texel.With(MaterialProperty.Base, new Vector4(color, 1f)).With(MaterialProperty.Conductor, new Vector4(color, metalness))
                .With(MaterialProperty.Specular, material_texel.Unformed.Values(MaterialProperty.Specular));
        }
    }

    // --- [FIELDS]

    private static string RangeField(TextureLane lane) => string.Create(CultureInfo.InvariantCulture, $"{RangePrefix}{lane.Property.Exchange}.{lane.Index}");

    internal static Option<TextureFile> Stated(Map<string, string> fields)
        => fields.Find(LayoutField).Bind(static layout => Optional(JsonSerializer.Deserialize<TextureFile>(layout, FormatListing.Json)))
            .Map(file => file with { Channels = file.Channels.Map(lane => lane with { Range = fields.Find(RangeField(lane)).Bind(Span) }).Strict() });

    private static Option<LevelRange> Span(string text)
        => text is ['[', .. var inner, ']'] ? MaterialExpression.Parsed(inner).Filter(_ => inner.Count(static letter => letter is ',') is 1).Map(static pair => new LevelRange(pair.X, pair.Y)) : None;
}
