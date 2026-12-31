using System.Globalization;
using System.IO.Compression;
using System.Numerics;
using System.Runtime.Intrinsics;
using System.Text;
using System.Text.Json;
using Rasm.Imaging;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Maps;
using Rasm.Storage.Files;
using Rasm.Traversals;
using static Rasm.Materials.MaterialTypes;

namespace Rasm.Materials.Interchange;

// --- [TYPES] ---------------------------------------------------------------------------

[ObjectFactory<string>(UseForSerialization = SerializationFrameworks.SystemTextJson)]
[ValidationError<Fault<ImagingReason>>]
public sealed partial record TextureLane(MaterialProperty Property, int Index = 0, bool Inverted = false) : IConvertible<string> {
    public Option<LevelRange> Range { get; init; }

    internal TexelChannel Channel => Property.Channel;

    internal (MaterialProperty Property, int Index) Stored => (Property, Index) switch {
        (MaterialProperty.Color, 3) => (MaterialProperty.GeometryOpacity, 0),
        (MaterialProperty.Color, _) => (MaterialProperty.Base, Index),
        _ => Channel is { Derived: true, Lanes: 1 } ? (Channel.Sources[0], Index) : (Property, Index),
    };

    internal Seq<MaterialProperty> Sources => (Property, Index) switch {
        (MaterialProperty.Color, 3) => [MaterialProperty.GeometryOpacity],
        (MaterialProperty.Color, _) => Channel.Sources.Filter(static source => source is not MaterialProperty.GeometryOpacity),
        _ => Property.Sources,
    };

    internal int Address => (int)Stored.Property + Stored.Index;
    internal (MaterialProperty? Derived, int Component) Key => Channel.Derived ? (Property, Index) : (null, Address);

    internal Option<LevelRange> Limits
        => Range || Channel switch {
            { Color: true } when Index < 3 || Property is MaterialProperty.Color or MaterialProperty.Conductor => Some(new LevelRange(0f, 1f)),
            { Transform: material_transform.axis } when Index is 0 => Some(new LevelRange(0f, 1f)),
            { Least: > float.MinValue, Most: < float.MaxValue } => Some(new LevelRange(Channel.Least, Channel.Most)),
            _ => Option<LevelRange>.None,
        };

    public static Seq<TextureLane> Every(MaterialProperty property)
        => toSeq(Enumerable.Range(0, property.Lanes)).Map(lane => new TextureLane(property, lane)).Strict();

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
                .Bind(found => Fault.Unless(index < found.Lanes, ImagingReason.Range, address).Map(_ => new TextureLane(found.Property, index, inverted)));
    }

    public string ToValue() => string.Create(CultureInfo.InvariantCulture, $"{(Inverted ? "-" : "")}{Channel.Exchange}.{Index}");
}

public sealed record TextureFile(string Suffix, Seq<TextureLane> Channels) {
    private static readonly System.Collections.Generic.Comparer<byte[]> s_suffixOrder = System.Collections.Generic.Comparer<byte[]>.Create(static (left, right) => left.AsSpan().SequenceCompareTo(right));

    public bool Color { get; init; }
    public OutputDepth Depth { get; init; } = OutputDepth.UInt8;

    public static Seq<string> Suffixes(string path) {
        string[] parts = Path.GetFileNameWithoutExtension(path).Split(['_', '-', ' ', '.'], StringSplitOptions.RemoveEmptyEntries);
        return toSeq(parts).Map((_, index) => string.Concat(parts.Skip(index).TakeWhile(static part => !char.IsAsciiDigit(part[0])))).Filter(static name => name.Length > 0);
    }

    public static Seq<TextureFile> Of(MaterialProperty property) {
        TexelChannel channel = property.Channel;
        Seq<TextureLane> lanes = TextureLane.Every(property);
        return channel is { Color: true, Lanes: 4 }
            ? [new(channel.Exchange, lanes.Take(3).Strict()) { Color = true, Depth = OutputDepth.UInt16 }, Weight(lanes[3]) with { Depth = OutputDepth.UInt16 }]
            : [new(channel.Exchange, lanes) { Color = channel.Color, Depth = OutputDepth.UInt16 }];

        TextureFile Weight(TextureLane lane)
            => toSeq(MaterialListing.Current.Channels).Find(part => part.Lanes is 1 && (int)part.Property == lane.Address)
                .Match(Some: static part => new TextureFile(part.Exchange, [new TextureLane(part.Property)]),
                    None: () => new TextureFile(channel.Inputs.At(1).IfNone($"{channel.Exchange}_weight"), [lane]));
    }

    internal static Seq<(T Source, TextureLane Lane, int Index)> Winners<T>(Seq<(T Source, TextureFile File, bool IsStated)> sources)
        => toSeq(sources.Bind(static row => {
            byte[] suffix = row.IsStated ? Encoding.UTF8.GetBytes(row.File.Suffix) : [];
            return row.File.Channels.Map((lane, index) => (row.Source, row.File, row.IsStated, Lane: lane, Index: index, Suffix: suffix));
        })
            .OrderBy(static row => row.IsStated ? (-row.File.Depth.Bits, row.File.Color && row.Index < 3, row.Lane.Inverted) : default)
            .ThenBy(static row => row.Suffix, s_suffixOrder).ThenBy(static row => row.IsStated ? row.Index : 0)
            .DistinctBy(static row => row.Lane.Key)).Map(static row => (row.Source, row.Lane, row.Index)).Strict();

    internal Seq<LevelRange> Ranges(Func<TextureLane, LevelRange> inferred)
        => Channels.Map(lane => Channels.Filter(peer => (peer.Property, peer.Index) == (lane.Property, lane.Index)).Choose(static peer => peer.Range).Head.IfNone(() => inferred(lane))).Strict();

    internal PackedPicture Packed(
        MaterialMaps maps, Seq<MaterialProperty> sources, Func<material_texel, material_texel> folded, Seq<LevelRange> ranges, Func<TextureLane, bool> projects) {
        ImmutableArray<(TextureLane Lane, float Gain, float Offset, bool Projected)> lanes = [.. Enumerable.Range(0, int.Max(3, Channels.Count)).Select(slot => {
            (TextureLane lane, LevelRange range) = (Channels[int.Min(slot, Channels.Count - 1)], ranges[int.Min(slot, Channels.Count - 1)]);
            float gain = range.High > range.Low ? (lane.Inverted ? -1f : 1f) / (range.High - range.Low) : 0f;
            return (lane, gain, (lane.Inverted ? 1f : 0f) - range.Low * gain, projects(lane));
        })];
        bool projected = Channels.Exists(projects);
        return new(Suffix, maps, sources, Values, Each(static lane => lane.Gain, 0f), Each(static lane => lane.Offset, 1f)) { Color = Color, Alpha = lanes.Length is 4, Depth = Depth };

        Vector4 Each(Func<(TextureLane Lane, float Gain, float Offset, bool Projected), float> read, float last)
            => new(read(lanes[0]), read(lanes[1]), read(lanes[2]), lanes.Length is 4 ? read(lanes[3]) : last);

        Vector4 Values(material_texel texel) {
            material_texel seen = projected ? folded(texel) : texel;
            return new(Value(0), Value(1), Value(2), lanes.Length is 4 ? Value(3) : 1f);

            float Value(int index) => (lanes[index].Projected ? seen : texel).Values(lanes[index].Lane.Property)[lanes[index].Lane.Index];
        }
    }
}

public sealed record TextureSet(string Profile, Seq<TextureFile> Textures) : MaterialFormat {
    private sealed record Sheet(TextureFile File, Seq<LevelRange> Ranges, PackedPicture Picture) {
        internal float Step(int index) => (Ranges[index].High - Ranges[index].Low) / File.Depth.Levels.Map(static levels => levels.MaxCode).IfNone(float.PositiveInfinity);

        internal float Read(int index, float value)
            => File.Channels[index].Channel.Transform is material_transform.identity && Step(index) > 1f ? float.NaN : float.Clamp(value, Ranges[index].Low, Ranges[index].High);
    }

    private sealed record Packing(
        Seq<Sheet> Sheets, MaterialValues Constants, Option<float> White, Func<TextureLane, Seq<MaterialProperty>> Shown, Func<material_texel, TextureLane, float> Value) {
        internal Seq<(Sheet Sheet, TextureLane Lane, int Index)> Winners { get; } = TextureFile.Winners(Sheets.Map(static sheet => (sheet, sheet.File, true)));
    }

    private sealed class Recovery {
        private sealed record Group(TexelChannel Channel, ImmutableArray<(int Lane, int At)> Samples,
            ImmutableArray<(MaterialProperty Property, ImmutableArray<int> Lanes, Func<material_texel, Vector4, Vector4> Value)> Outputs);

        private readonly material_texel _initial;
        private readonly ImmutableArray<Group> _groups;
        private readonly bool _divided;
        private readonly bool _raised;

        internal Seq<MaterialProperty> Written { get; }

        internal Recovery(Seq<(TextureLane Lane, bool IsStated)> lanes, MaterialValues constants, Option<float> luminance) {
            HashSet<int> known = constants.Lanes.TryAddRange(lanes.Filter(static row => !row.Lane.Channel.Derived).Map(static row => row.Lane.Address));
            bool metallic = known.Contains((int)MaterialProperty.BaseMetalness);
            _raised = !known.Contains((int)MaterialProperty.CoatHeight);
            _divided = !metallic && lanes.ForAll(static row => !row.IsStated)
                && Seq(MaterialProperty.Base, MaterialProperty.Specular).ForAll(tint => lanes.Exists(row => row.Lane.Stored == (tint, 0)));
            _initial = lanes.Filter(row => row.Lane is { Index: < 3, Channel: { Derived: false, Color: true, Lanes: 4 } } && !known.Contains((int)row.Lane.Property + 3))
                .Fold(constants.Texel, (texel, row) => {
                    Vector4 value = texel.Values(row.Lane.Property);
                    return texel.With(row.Lane.Property, value with { W = luminance.Filter(_ => row.Lane.Property is MaterialProperty.Emission).IfNone(row.IsStated ? value.W : 1f) });
                });
            _groups = [
                .. lanes.Map(static (row, at) => (row.Lane, row.IsStated, At: at)).GroupBy(static row => row.Lane.Property).OrderBy(static group => (group.Key.Channel.Derived, group.Key))
                    .Select(rows => new Group(rows.Key.Channel, [.. rows.Select(static row => (row.Lane.Index, row.At))], [.. Outputs(rows.Key.Channel, toSeq(rows))])),
            ];
            Seq<MaterialProperty> outputs = [
                .. _groups.SelectMany(static group => group.Outputs).Select(static output => output.Property).Distinct(), .. _divided ? Seq(MaterialProperty.Conductor) : [],
            ];
            Written = outputs.Filter(property => !(_divided && property is MaterialProperty.Specular) && !outputs.Exists(held => held.Channel.Covers(property.Channel))).Strict();

            Seq<(MaterialProperty Property, ImmutableArray<int> Lanes, Func<material_texel, Vector4, Vector4> Value)> Outputs(TexelChannel channel, Seq<(TextureLane Lane, bool IsStated, int At)> rows)
                => !channel.Derived ? [(channel.Property, [.. rows.Map(static row => row.Lane.Index)], static (_, value) => value)]
                    : channel.Inverse.Map(output => (output.Property, Lanes: Recovered(channel, output.Property,
                            rows.Filter(row => metallic || row.IsStated || output.Property is not MaterialProperty.Conductor).Map(static row => row.Lane.Index))
                        .Filter(lane => !known.Contains((int)output.Property + lane)).ToImmutableArray(), output.Value)).Filter(static output => !output.Lanes.IsEmpty);
        }

        internal material_texel Texel<T>(T source, Func<T, int, float> read) {
            material_texel texel = _initial;
            foreach (Group group in _groups) {
                Vector4 value = default;
                foreach ((int lane, int at) in group.Samples)
                    value = value.WithElement(lane, read(source, at));
                foreach ((MaterialProperty property, ImmutableArray<int> lanes, Func<material_texel, Vector4, Vector4> inverse) in group.Outputs) {
                    Vector4 given = inverse(texel, group.Channel.Transform is material_transform.direction_up ? TexturePart.Facing(value) : value);
                    foreach (int lane in lanes)
                        MaterialTexels.At(ref texel, property.Channel)[lane] = given[lane];
                }
            }

            return (_divided ? Parted(texel) : texel) with { coat_height = _raised ? texel.height : texel.coat_height };
        }

        private static material_texel Parted(material_texel texel) {
            (Vector3 color, float metalness) = SurfaceModel.Divided(texel.surface.@base.AsVector3(), texel.surface.specular.AsVector3());
            return texel.With(MaterialProperty.Base, new Vector4(color, 1f)).With(MaterialProperty.Conductor, new Vector4(color, metalness))
                .With(MaterialProperty.Specular, material_texel.Unformed.Values(MaterialProperty.Specular));
        }
    }

    private const string LayoutField = "material:texture";
    private const string RangePrefix = "material:";

    private static readonly string s_luminance = RangePrefix + MaterialProperty.Emission.Channel.Inputs[1];
    private static readonly Seq<MaterialProperty> s_layers = [MaterialProperty.Coat, MaterialProperty.Subsurface, MaterialProperty.Transmission, MaterialProperty.Fluorescence];

    private static readonly FrozenSet<MaterialProperty> s_seen = FrozenSet.ToFrozenSet([
        .. SurfacePicture.Substrate, .. SurfacePicture.Highlight, MaterialProperty.Specular, MaterialProperty.SpecularIor, MaterialProperty.Slope, MaterialProperty.CoatSlope,
        MaterialProperty.CoatAnisotropy, MaterialProperty.CoatSlopeCovariance,
    ]);

    public static TextureSet OpenPbr { get; } = Of("OpenPBR", FidelityTable.OpenPbr.Own) with { OmitUniform = true };

    public static FrozenDictionary<string, TextureSet> Profiles { get; } = FormatListing.Current.Profiles.Select(static row => new TextureSet(row.Key, row.Value)).Append(OpenPbr)
        .ToFrozenDictionary(static set => set.Profile, StringComparer.OrdinalIgnoreCase);

    public bool OmitUniform { get; init; }
    public PixelExtent SampleGrid { get; init; } = PixelExtent.Validated(512, 512).ThrowIfFail();
    public int MaxRecursionDepth { get; init; } = 2;
    public Option<UnitsNet.Length> Width { get; init; }
    public Option<UnitsNet.Length> Relief { get; init; }
    public override Seq<string> Extensions { get; } = [".zip"];

    public TextureSet() : this(Separate.Profile, Separate.Textures) { }

    public static TextureSet Gltf => Profiles["gltf"];
    public static TextureSet Unreal => Profiles["unreal"];
    public static TextureSet Unity => Profiles["unity"];
    public static TextureSet Separate => Profiles["separate"];
    public override string Name => $"Texture set, {Profile}";
    public override Seq<MaterialProperty> Properties => (Textures.Bind(static file => file.Channels.Bind(static lane => lane.Sources)) + (SharesColor ? toSeq(s_seen) : [])).Distinct().Strict();

    internal Fin<Unit> Validated
        => from unique in Fault.Unless(Textures.Map(static file => file.Suffix).ToFrozenSet(StringComparer.OrdinalIgnoreCase).Count == Textures.Count, ImagingReason.Repeated, Profile)
           from files in Textures.Traverse(static file => Fault.Unless(file.Channels.Count is >= 1 and <= 4
               && ImageFormat.Png.Depths.Exists(depth => depth == file.Depth), ImagingReason.Unsupported, file.Suffix)).As()
           select unit;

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

    // --- [CONTENT]

    internal bool Has(MaterialProperty property) => Textures.Exists(file => file.Channels.Exists(lane => lane.Property == property));
    internal bool SharesColor => Textures.Exists(static file => file.Channels.Exists(static lane => lane is { Property: MaterialProperty.Color, Index: < 3 }));
    internal bool States(MaterialProperty property, int index) => Textures.Exists(file => file.Channels.Exists(lane => lane.Address == (int)property + index));
    internal bool Joins => Has(MaterialProperty.JoinedRoughness) || Has(MaterialProperty.JoinedDirection);
    private static bool Sees(TextureLane lane) => lane.Channel.Derived && lane.Sources[0] is MaterialProperty.Base or MaterialProperty.SpecularRoughness or MaterialProperty.Slope;

    internal bool Shares(MaterialProperty property) => property.Owner is MaterialProperty.Haze ? !States(property, 0)
        : property is MaterialProperty.Base or MaterialProperty.Conductor && SharesColor;

    // --- [LOSSES]

    public override Fin<Seq<PropertyFidelity>> Fidelity(MaterialMaps maps)
        => from stored in maps.Stored
           from packing in Packed(stored)
           select material_texel.Properties.Filter(stored.Matters).Map(property => Fidelity(stored, packing, property)).Strict();

    private PropertyFidelity Fidelity(MaterialMaps maps, Packing packing, MaterialProperty property) {
        Seq<(Sheet Sheet, TextureLane Lane, int Index)> shown = packing.Winners.Filter(row => packing.Shown(row.Lane).Exists(source => property.Floats.Contains((int)source))).Strict();
        HashSet<MaterialProperty> reads = toHashSet(shown.Bind(static row => row.Sheet.Picture.Sources).Distinct());
        ImmutableArray<(Sheet Sheet, TextureLane Lane, int Index)> given = [.. packing.Winners.Filter(row => row.Sheet.Picture.Sources.Exists(reads.Contains))];
        Recovery recovery = new(toSeq(given).Map(static row => (row.Lane, true)).Strict(), packing.Constants, packing.White);
        Func<material_texel, int, float> read = (texel, at) => given[at].Sheet.Read(given[at].Index, packing.Value(texel, given[at].Lane));
        Vector4 step = new(shown.Map(static row => row.Sheet.Step(row.Index)).Max(0f));
        bool held = !shown.IsEmpty || property.Floats.Any(packing.Constants.Lanes.Contains);
        Vector4 same = held ? maps.Range(property, [.. reads, property.Owner, MaterialProperty.Conductor, MaterialProperty.Coverage], Same).Least : Vector4.Zero;
        Seq<int> lost = toSeq(Enumerable.Range(0, property.Lanes)).Filter(lane => same[lane] is 0f).Strict();
        Fidelity result = lost.IsEmpty ? Interchange.Fidelity.Kept : held ? Interchange.Fidelity.Approximated : Interchange.Fidelity.Dropped;
        PropertyFidelity rule = FidelityTable.Textures.Row(maps, property);
        return new(result) {
            Reader = Name, Property = property,
            As = shown.IsEmpty ? None : Some(string.Join(", ", packing.Sheets.Filter(sheet => shown.Exists(row => ReferenceEquals(row.Sheet, sheet))).Map(static sheet => sheet.File.Suffix))),
            Reason = lost.IsEmpty ? None : (rule.Fidelity == result ? rule.Reason : None) || Some($"The files change {string.Join(", ", lost.Map(lane => new TextureLane(property, lane).ToValue()))}"),
        };

        Vector4 Same(material_texel texel, Vector4 value) {
            Vector4 near = Vector4.ConditionalSelect(Vector4.LessThanOrEqual(Vector4.Abs(recovery.Texel(texel, read).Values(property) - value), step), Vector4.One, Vector4.Zero);
            return texel.coverage <= 0f && property is not MaterialProperty.Coverage ? new Vector4(float.NaN)
                : property.Shows(texel) ? near : Vector4.One with { W = property is MaterialProperty.Base ? 1f : near.W };
        }
    }

    // --- [WRITING]

    public override IO<Seq<(string Name, BlobSource Source)>> Files(MaterialMaps maps, string file)
        => IO.lift(() => from stored in maps.Stored
                         from packing in Packed(stored)
                         let pictures = packing.Sheets.Map(static sheet => sheet.Picture).Strict()
                         select Holds(file)
                             ? Seq((file, (BlobSource)new BlobSource.Writer(stream => Archived(stream, Path.GetFileNameWithoutExtension(file), pictures))))
                             : pictures.Map(picture => ($"{file}/{PackedPicture.FileName(file, picture.Suffix)}", (BlobSource)new BlobSource.Writer(picture.Write))).Strict());

    private static IO<Unit> Archived(Stream stream, string stem, Seq<PackedPicture> pictures)
        => use(() => new ZipArchive(stream, ZipArchiveMode.Create, leaveOpen: true)).Bind(archive => pictures.IterM(picture =>
            use(() => archive.CreateEntry(PackedPicture.FileName(stem, picture.Suffix), CompressionLevel.NoCompression).Open()).Bind(picture.Write).Bracket())).Bracket();

    private Fin<Packing> Packed(MaterialMaps maps) {
        bool raised = maps.States(MaterialProperty.CoatHeight) && States(MaterialProperty.Height, 0) && !States(MaterialProperty.CoatHeight, 0);
        bool covered = raised && maps.Meets(FidelityCondition.Covered, MaterialProperty.Height);
        (Seq<MaterialProperty> sunk, Seq<MaterialProperty> apart) = s_layers.Partition(weight =>
            SharesColor && maps.Reaches(weight, 3) && !Enumerable.Range(0, weight.Lanes).Any(index => States(weight, index)));
        bool takes = !sunk.IsEmpty;
        Seq<TextureFile> needed = Textures.Filter(file => file.Channels.Exists(lane => (takes && Sees(lane)) || Sources(lane).Exists(source => OmitUniform ? maps.Varies(source) : maps.States(source)))).Strict();
        Seq<TextureFile> files = needed.IsEmpty ? Textures.Take(1) : needed;
        Seq<TextureLane> lanes = files.Bind(static file => file.Channels).Strict();
        HashSet<int> direct = toHashSet(lanes.Filter(static lane => !lane.Channel.Derived).Map(static lane => lane.Address));
        const int Luminance = (int)MaterialProperty.Emission + 3;
        Option<float> white = lanes.Exists(static lane => lane is { Property: MaterialProperty.Emission, Index: < 3 }) && !direct.Contains(Luminance)
            ? Some(maps.Range(MaterialProperty.Emission, [MaterialProperty.Coverage], static (texel, light) => texel.coverage > 0f ? light : new Vector4(float.NaN)).Most.W) : None;
        Seq<(TexelChannel Channel, int Lane, float Value)> uniform = MaterialExr.Constants(maps).Filter(row => Survives(row.Channel.Property)).Strict();
        HashSet<int> known = direct.TryAddRange(uniform.Map(static row => (int)row.Channel.Property + row.Lane));
        HashSet<int> given = direct.TryAddRange(white.Map(static _ => Luminance).ToSeq() + toSeq(lanes.Filter(static lane => lane.Channel.Derived).GroupBy(static lane => lane.Property))
            .Filter(group => toSeq(group).Bind(Sources).Exists(source => maps.Matters(source) && !source.Floats.All(known.Contains))).Bind(static group => Replaced(group.Key.Channel, toSeq(group))));
        Seq<(TexelChannel Channel, int Lane, float Value)> stated = uniform.Filter(row => !given.Contains((int)row.Channel.Property + row.Lane)).Strict();
        Map<string, string> fields = white.Fold(MaterialExr.Fields(maps, stated), static (held, level) => held.AddOrUpdate(s_luminance, level.ToString("R", CultureInfo.InvariantCulture)));
        return Validated.Bind(_ => Fault.Unless(maps.Reaches(MaterialProperty.Coverage), ImagingReason.NoSamples, Profile)).Map(_ => new Packing(
            files.Map(Written).Strict(), stated.Fold(MaterialValues.Empty, static (held, row) => held.With(row.Channel.Property, row.Lane, row.Value)), white, Shown, Value));

        Sheet Written(TextureFile file) {
            Seq<LevelRange> ranges = file.Ranges(lane => lane.Limits.IfNone(() => Reached(lane)));
            return new(file, ranges, file.Packed(maps, file.Channels.Bind(Sources).Distinct().Strict(), Folded, ranges, Projects) with {
                Metadata = FileMetadata.Empty with {
                    Fields = fields.AddOrUpdate(LayoutField, JsonSerializer.Serialize(file, FormatListing.Json)).AddOrUpdateRange(file.Channels.Map((lane, index) =>
                        (RangeField(lane), string.Create(CultureInfo.InvariantCulture, $"[{ranges[index].Low}, {ranges[index].High}]")))),
                },
            });
        }

        bool Survives(MaterialProperty property) => !(raised && property is MaterialProperty.Height) && !sunk.Exists(weight => weight == property.Owner)
            && (!Joins || property.Owner is not MaterialProperty.Haze || Has(property));

        bool Projects(TextureLane lane)
            => (raised && lane.Property is MaterialProperty.Height) || (takes && Sees(lane)) || (white.IsSome && lane is { Property: MaterialProperty.Emission, Index: < 3 });

        Seq<MaterialProperty> Sources(TextureLane lane)
            => lane.Sources + (raised && lane.Property is MaterialProperty.Height ? Seq(MaterialProperty.CoatHeight) : []) + (takes && Sees(lane) ? toSeq(s_seen) : []);

        Seq<MaterialProperty> Shown(TextureLane lane) => Sources(lane).Filter(source => lane.Sources.Exists(own => own == source)
            ? !(covered && source is MaterialProperty.Height) : source is MaterialProperty.CoatHeight || sunk.Exists(weight => weight == source.Owner));

        static Seq<int> Replaced(TexelChannel channel, Seq<TextureLane> lanes)
            => channel.Inverse.Bind(row => Recovered(channel, row.Property, lanes.Map(static lane => lane.Index).Distinct()).Map(lane => (int)row.Property + lane))
                + (channel.Color && lanes.Exists(static lane => lane.Index < 3) ? Seq((int)MaterialProperty.ConductorWeight) : []);

        LevelRange Reached(TextureLane lane) {
            LaneRange range = maps.Range(lane.Property, Sources(lane).Add(MaterialProperty.Coverage), (texel, _)
                => new Vector4(Value(texel, lane) is var value && texel.coverage > 0f && float.Abs(value) < float.MaxValue ? value : float.NaN));
            return float.IsFinite(range.Least.X) ? new LevelRange(range.Least.X, range.Most.X) : new LevelRange(0f, 0f);
        }

        float Value(material_texel texel, TextureLane lane) => (Projects(lane) ? Folded(texel) : texel).Values(lane.Property)[lane.Index];

        material_texel Folded(material_texel texel) {
            Vector4 emission = texel.surface.emission.AsVector4();
            material_texel lit = texel with {
                height = raised ? texel.coat_height : texel.height,
                surface = texel.surface with { emission = white.Map(level => MaterialX.Dimmed(emission, level)).IfNone(emission).AsVector128() },
            };
            return takes && apart.Fold(lit, static (held, weight) => held.With(weight, material_texel.Unformed.Values(weight))).surface is var taken
                ? material_layers_taken(lit, taken, Joins, MaterialLibrary.Daylight(taken)) : lit;
        }
    }

    // --- [READING]

    public override IO<Seq<MaterialImport>> Read(string path)
        => from files in IO.lift(() => Directory.Exists(path)
               ? toSeq(Directory.EnumerateFiles(path, "*", new EnumerationOptions { RecurseSubdirectories = true, MaxRecursionDepth = MaxRecursionDepth })).Strict() : Seq(path))
           from matches in Match(files, SampleGrid)
           from read in Read(matches)
           select read;

    public static IO<Seq<TextureMatch>> Match(Seq<string> files, PixelExtent? sampleGrid = null) => TextureMatch.Of(files, sampleGrid ?? Separate.SampleGrid);

    public IO<Seq<MaterialImport>> Read(Seq<TextureMatch> matches)
        => from read in toSeq(matches.GroupBy(static match => match.Material, StringComparer.OrdinalIgnoreCase)).MapM(files => Read(files.Key, TextureMatch.Chosen(toSeq(files).Strict())))
           let found = read.Somes().Strict()
           from any in IO.lift(Fault.Unless(!found.IsEmpty, ImagingReason.Missing, string.Join(", ", matches.Map(static match => match.Label))))
           select found;

    private IO<Option<MaterialImport>> Read(string name, (Seq<TextureMatch> Kept, Seq<TextureMatch> Left) files)
        => files.Kept.IsEmpty ? IO.pure(Option<MaterialImport>.None)
            : from pictures in files.Kept.MapM(static match => match.Opened)
              from read in IO.lift(() => Assembled(pictures))
              select Some(new MaterialImport(name, read.Maps, (files.Left + read.Flat).Map(static match => match.Label).Strict()) { AssumedWidth = read.Assumed });

    private Fin<(MaterialMaps Maps, Option<UnitsNet.Length> Assumed, Seq<TextureMatch> Flat)> Assembled(Seq<TexturePicture> pictures) {
        PixelFrame largest = pictures.Tail.Fold(pictures[0].Values, static (held, next) => (long)next.Values.Size.Width * next.Values.Size.Height > (long)held.Size.Width * held.Size.Height ? next.Values : held);
        Map<string, string> fields = pictures.Fold(Map<string, string>(), static (held, picture)
            => held.AddOrUpdateRange((picture.Match.IsStated ? picture.Match.Metadata.Fields.Remove(LayoutField) : picture.Match.Metadata.Fields).ToSeq()));
        return from description in MaterialExr.Read(fields.Filter(static (key, value) => !string.Equals(key, s_luminance, StringComparison.Ordinal)
                   && !(key.StartsWith(RangePrefix, StringComparison.Ordinal) && Span(value).IsSome)))
               let edges = (description.Across.IfNone(WrapMode.Periodic), description.Down.IfNone(WrapMode.Periodic))
               let sources = pictures.Map(picture => (picture.Match, Parts: picture.Parts(largest.Size, edges))).Strict()
               let direct = sources.Bind(static source => source.Parts).Filter(static part => !part.Cut).Strict()
               let share = Relief.IsSome ? Option<float>.None : PictureReading.Relief(direct, largest.Size, SampleGrid)
               let stated = Width || description.Pitch.Map(pitch => pitch * largest.Extent.Width)
               let assumed = share.Filter(_ => stated.IsNone).Map(static _ => UnitsNet.Length.FromMeters(1d))
               let width = stated || assumed
               let relief = Relief.Map(static height => Raised((float)height.Meters)) || share.Bind(ratio => width.Map(across => Raised(ratio * (float)across.Meters)))
               let opaque = description.Values.Lanes.Contains((int)MaterialProperty.GeometryOpacity) || direct.Exists(static part => part.Lane.Stored.Property is MaterialProperty.GeometryOpacity)
               let parts = direct.Choose(part => part.Unscaled ? relief.Map(range => part with { Range = range }) : Some(part))
                   + sources.Bind(static source => source.Parts).Filter(static part => part.Cut).Take(opaque ? 0 : 1)
               from laid in Formed([.. parts], description, fields.Find(s_luminance).Bind(MaterialExpression.Parsed).Map(static value => value.X), largest)
               let flat = sources.Filter(source => source.Parts.ForAll(part => part.Unscaled && relief.IsNone)).Map(static source => source.Match).Strict()
               select laid.Placement is MapPlacement.Tile tile ? (laid with { Placement = tile with { Width = width } }, assumed, flat) : (laid, Option<UnitsNet.Length>.None, flat);

        static LevelRange Raised(float height) => height < 0f ? new LevelRange(-height, 0f) : new LevelRange(0f, height);
    }

    private static Fin<MaterialMaps> Formed(ImmutableArray<TexturePart> parts, MaterialExr.Description description, Option<float> luminance, PixelFrame shape) {
        Recovery recovery = new(toSeq(parts).Map(static part => (part.Lane, part.IsStated)).Strict(), description.Values, luminance);
        Func<int, int, float> read = (index, at) => parts[at].At(index);
        return recovery.Written.IsEmpty && !description.Values.Lanes.IsEmpty ? MaterialMaps.Of(description.Values).Map(description.Applied)
            : MaterialMaps.Of(shape.Extent, shape.Window, recovery.Written, index => recovery.Texel(index, read)).Bind(maps => description.Completed(maps, recovery.Written));
    }

    private static Seq<int> Recovered(TexelChannel channel, MaterialProperty property, Seq<int> supplied) {
        (Seq<int> pair, Seq<int> color) = (supplied.Filter(static lane => lane < 2).Strict(), supplied.Filter(static lane => lane < 3).Strict());
        return (channel, property) switch {
            ( { Color: true }, MaterialProperty.GeometryOpacity) => supplied.Filter(static lane => lane is 3).Map(static _ => 0),
            ( { Color: true }, MaterialProperty.Base) when !color.IsEmpty => color.Add(3),
            ( { Color: true }, _) => color,
            ( { Transform: material_transform.direction_up }, _) => pair.Count is 2 || supplied.Exists(static lane => lane is 2) ? pair : [],
            ( { Transform: material_transform.axis }, _) => pair.Count is 2 ? pair : [],
            _ => supplied,
        };
    }

    // --- [METADATA]

    private static string RangeField(TextureLane lane) => string.Create(CultureInfo.InvariantCulture, $"{RangePrefix}{lane.Property.Exchange}.{lane.Index}");

    internal static Option<TextureFile> Stated(Map<string, string> fields)
        => fields.Find(LayoutField).Bind(static layout => Try.lift(() => Optional(JsonSerializer.Deserialize<TextureFile>(layout, FormatListing.Json))).Run().IfFail(Option<TextureFile>.None))
            .Filter(static file => file.Channels.Count is >= 1 and <= 4)
            .Map(file => file with { Channels = file.Channels.Map(lane => lane with { Range = fields.Find(RangeField(lane)).Bind(Span) }).Strict() });

    private static Option<LevelRange> Span(string text)
        => text is ['[', .. var inner, ']'] ? MaterialExpression.Parsed(inner).Filter(_ => inner.Count(static letter => letter is ',') is 1).Map(static pair => new LevelRange(pair.X, pair.Y)) : None;
}
