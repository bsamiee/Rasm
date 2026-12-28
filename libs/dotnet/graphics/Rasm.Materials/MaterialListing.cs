using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
using System.Numerics;
using System.Numerics.Tensors;
using System.Resources;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;
using Rasm.Materials.Maps;
using Rasm.Traversals;
using Wacton.Unicolour;

namespace Rasm.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MaterialChannel(
    material_property Property, string Name, string Title, string Exchange, Seq<string> Inputs, bool Color, bool Derived, Seq<material_property> Sources,
    material_transform Transform, int Lanes, parameter_unit Unit, string Code, float Least, float Most, string Meaning, Seq<float> Unformed) {
    internal bool Covers(MaterialChannel other) => other.Property != Property && Property <= other.Property && (int)other.Property + other.Lanes <= (int)Property + Lanes;
}

// --- [MATERIALS]

[Description("What a library can lay by itself: a body, a finish or a wear over one, or several layers laid as one. A caller states materials of their own in the same form")]
public sealed record ListedMaterial([property: Description("Tells it from every other of its library. A file or an order can keep it")] string Name, string Title) {
    [Description("What it does in a design, none for a material of the caller")]
    public Option<material_role> Role { get; init; }

    [Description("What it is one of, as Fired clay. Empty for several layers")]
    public string Kind { get; init; } = "";

    [Description("Where its numbers come from")]
    public Option<string> Source { get; init; }

    [Description("Other words it is found by: names of the trade in any language, tags, a note or the name of its folder")]
    public Seq<string> Terms { get; init; }

    [Description("How it looks at its own width. A finish or wear has the colors it brings, and none where it only shows what lies under it")]
    public Option<Appearance> Appearance { get; init; }

    [Description("Its base color without light, which repeats at all four edges: the name of a file beside the file of looks, and the real size of what it covers")]
    public Option<(string File, UnitsNet.Length Width, UnitsNet.Length Height)> Picture { get; init; }

    [Description("Text of its design, none for a material that has a name alone")]
    public Option<string> Design { get; init; }

    [Description("The material as a design to edit, save and form")]
    public Fin<MaterialDesign> Open(MaterialLibrary? library = null) => Design.ToFin(Fault.Of(MaterialReason.Missing, Title)).Bind(text => MaterialDesign.Read(text, library));
}

[Description("Named values of one record, as a bond or a clay. A design started from it keeps the name")]
public sealed record MaterialPreset<TRecord> where TRecord : unmanaged {
    private readonly MaterialListing _listing;

    public string Name { get; }

    public string Title => Stated.Title;
    public string Family => Stated.Family;

    [Description("Where its numbers come from")]
    public Option<string> Source => Stated.Source;

    [Description("Other names of the trade, in any language")]
    public Seq<string> Synonyms => Stated.Synonyms;

    [Description("Its numbers and lists. A field or curve that drives a control stands in the preset alone")]
    public TRecord Value => _listing.Value<TRecord>(Name);

    private MaterialPreset Stated => _listing.Record(typeof(TRecord).Name).Bind(record => record.Preset(Name)).IfNone(() => new MaterialPreset { Name = Name, Title = Name });

    internal MaterialPreset(string name, MaterialListing? listing = null) => (Name, _listing) = (name, listing ?? MaterialListing.Current);

    public bool Equals(MaterialPreset<TRecord>? other) => other is not null && string.Equals(Name, other.Name, StringComparison.Ordinal);

    public override int GetHashCode() => Name.GetHashCode(StringComparison.Ordinal);

    public static implicit operator TRecord(MaterialPreset<TRecord> preset) => preset.Value;
}

[Description("One of the cases a control offers")]
public sealed record MaterialCase(string Name, string Title) {
    public string Meaning { get; init; } = "";

    [JsonInclude] internal long Value { get; init; }
}

// --- [CONTROLS]

[Description("Choice of a record, by its path, and the case it has to be")]
internal sealed record MaterialCondition(string Path, string Case);

[Description("Member of a record, as its header states it")]
[JsonPolymorphic(TypeDiscriminatorPropertyName = "kind")]
[JsonDerivedType(typeof(Number), "number")]
[JsonDerivedType(typeof(Color), "color")]
[JsonDerivedType(typeof(Choice), "choice")]
[JsonDerivedType(typeof(Entry), "entry")]
[JsonDerivedType(typeof(Surface), "surface")]
[JsonDerivedType(typeof(Field), "field")]
[JsonDerivedType(typeof(Word), "word")]
[JsonDerivedType(typeof(Part), "part")]
[JsonDerivedType(typeof(Rows), "rows")]
[JsonDerivedType(typeof(Picture), "picture")]
[JsonDerivedType(typeof(Guide), "guide")]
[JsonDerivedType(typeof(Response), "response")]
internal closed record MaterialParameter {
    [Description("Lanes that lie in the bytes of the record")]
    internal closed record Valued : MaterialParameter {
        public parameter_scalar Scalar { get; init; }
        public Seq<string> LaneNames { get; init; }

        [Description("Read once for a whole piece")]
        public bool PerPiece { get; init; }

        internal Arr<double> Read(ReadOnlySpan<byte> at, int count) {
            double[] lanes = new double[count];
            ignore(Scalar switch {
                parameter_scalar.float32 => Converted<float, double>(MemoryMarshal.Cast<byte, float>(at)[..count], lanes),
                parameter_scalar.uint32 => Converted<uint, double>(MemoryMarshal.Cast<byte, uint>(at)[..count], lanes),
                parameter_scalar.int32 => Converted<int, double>(MemoryMarshal.Cast<byte, int>(at)[..count], lanes),
                parameter_scalar.uint16 => Converted<ushort, double>(MemoryMarshal.Cast<byte, ushort>(at)[..count], lanes),
                parameter_scalar.uint8 => Converted<byte, double>(at[..count], lanes),
            });
            return toArray(lanes);
        }

        internal Unit Write(ReadOnlySpan<double> lanes, Span<byte> at)
            => Scalar switch {
                parameter_scalar.float32 => Converted(lanes, MemoryMarshal.Cast<byte, float>(at)),
                parameter_scalar.uint32 => Converted(lanes, MemoryMarshal.Cast<byte, uint>(at)),
                parameter_scalar.int32 => Converted(lanes, MemoryMarshal.Cast<byte, int>(at)),
                parameter_scalar.uint16 => Converted(lanes, MemoryMarshal.Cast<byte, ushort>(at)),
                parameter_scalar.uint8 => Converted(lanes, at),
            };

        private static Unit Converted<TFrom, TTo>(ReadOnlySpan<TFrom> from, Span<TTo> to) where TFrom : unmanaged, INumberBase<TFrom> where TTo : unmanaged, INumberBase<TTo> {
            TensorPrimitives.ConvertTruncating(from, to);
            return unit;
        }

        internal bool Whole => Scalar is not parameter_scalar.float32;
    }

    internal sealed record Number : Valued {
        [Description("Weight among the entries of the list that holds the record")]
        public bool Share { get; init; }

        [Description("Draw of a population, any number as good as another")]
        public bool Seed { get; init; }
    }

    [Description("First three lanes in linear Rec.709")]
    internal sealed record Color : Valued {
        public static Unicolour From(Arr<double> lanes)
            => new(Gamut.StandardRgb.Configuration, ColourSpace.RgbLinear, lanes[0], lanes[1], lanes[2], toSeq(lanes).At(3).IfNone(1d));

        public Arr<double> To(Unicolour color) => Gamut.StandardRgb.Linear(color) switch {
            var rgb when Lanes is 4 => [rgb.X, rgb.Y, rgb.Z, rgb.W],
            var rgb => [rgb.X, rgb.Y, rgb.Z],
        };
    }

    internal sealed record Choice(string Enumeration, Seq<MaterialCase> Cases) : Valued {
        [Description("Several cases can hold at once")]
        public bool Flags { get; init; }
    }

    [Description("Number of an entry of a list, counted from 1, 0 for none")]
    internal sealed record Entry([property: JsonPropertyName("part")] string List) : Valued;

    [Description("Number of the surface it reads, counted from 1, 0 for the one below")]
    internal sealed record Surface : Valued;

    [Description("Number of another field it reads, counted from 1, 0 for none")]
    internal sealed record Field : Valued;

    [Description("Name kept as the hash of its text")]
    internal sealed record Word : Valued;

    internal sealed record Part([property: JsonPropertyName("part")] string Record) : MaterialParameter;

    [Description("List of any length of one record")]
    internal sealed record Rows([property: JsonPropertyName("part")] string Record) : MaterialParameter;

    internal sealed record Picture : MaterialParameter;

    internal sealed record Guide : MaterialParameter;

    [Description("Curve from what it reads to the value it gives")]
    internal sealed record Response : MaterialParameter;

    [JsonPropertyName("path")]
    public required string Name { get; init; }

    public required string Title { get; init; }
    public required int Offset { get; init; }
    public string Meaning { get; init; } = "";
    public Option<parameter_subject> Subject { get; init; }

    [Description("Filled by the operation, so no control shows it and no design states it")]
    public bool Supplied { get; init; }

    [Description("List of the same record whose entries it counts")]
    public Option<string> Counts { get; init; }

    [Description("Case that gives it the memory it shares with other members, none where the memory is its own")]
    public Option<MaterialCondition> When { get; init; }

    [Description("Entries of an array, none for a single member")]
    public Option<int> Count { get; init; }

    [Description("Bytes from one entry of the array to the next")]
    public int Stride { get; init; }

    public int Lanes { get; init; }
    public parameter_unit Unit { get; init; }

    [Description("Unit in the Unified Code for Units of Measure")]
    public string Code { get; init; } = "";

    public Option<double> Least { get; init; }
    public Option<double> Most { get; init; }
    public Option<double> UsualLeast { get; init; }
    public Option<double> UsualMost { get; init; }

    internal Option<double> Low => UsualLeast || Least;
    internal Option<double> High => UsualMost || Most;

    [Description("Holds entries, as a list or an array does")]
    internal bool Repeats => this is Rows || Count.IsSome;
}

[Description("Where a member stands in a record, through the parts and entries that hold it")]
internal sealed record MaterialPlace(MaterialParameter Parameter, int Offset) {
    public Option<MaterialPlace> Within { get; init; }

    [Description("Entry of an array or a list, counted from 0, none for the whole member")]
    public Option<int> Entry { get; init; }

    [Description("Lane of a vector, counted from 0, none for the whole member")]
    public Option<int> Lane { get; init; }

    [Description("Taken from what holds the member where the member states none")]
    public Option<parameter_subject> Subject { get; init; }

    [Description("As a design writes it, such as kiln.heat, corners[3].reach or color[2]")]
    public string Path => Within.Map(static held => $"{held.Path}.").IfNone("") + Parameter.Name
        + (Entry || Lane).Map(static at => string.Create(CultureInfo.InvariantCulture, $"[{at}]")).IfNone("");

    [Description("What a person reads, as Joint width")]
    public string Title => Within.Map(held => $"{held.Label} {char.ToLowerInvariant(Label[0])}{Label[1..]}").IfNone(Label);

    [Description("As the title, without what holds it")]
    internal string Label => Entry.Map(at => string.Create(CultureInfo.InvariantCulture, $"{Parameter.Title} {at + 1}")).IfNone(Parameter.Title);

    [Description("Every part and entry that holds it, the nearest first")]
    public Seq<MaterialPlace> Around => Within.Map(static held => held.Cons(held.Around)).IfNone([]);

    [Description("The whole of a list or an array, and no entry of it")]
    public bool IsList => Parameter.Repeats && Entry.IsNone;

    [Description("None where the member holds no number of its own")]
    public Option<Arr<double>> Read(ReadOnlySpan<byte> record)
        => Parameter is MaterialParameter.Valued valued ? Some(valued.Read(record[Offset..], Lane.IsSome ? 1 : valued.Lanes)) : None;

    public Unit Write(ReadOnlySpan<double> lanes, Span<byte> record)
        => Parameter is MaterialParameter.Valued valued ? valued.Write(lanes, record[Offset..]) : unit;
}

// --- [RECORDS]

[Description("Values a record starts from. An entry of a list has the same form")]
internal sealed record MaterialPreset {
    public string Name { get; init; } = "";
    public string Title { get; init; } = "";
    public string Family { get; init; } = "";
    public Option<string> Source { get; init; }
    public Seq<string> Synonyms { get; init; }
    public Option<Appearance> Appearance { get; init; }

    [Description("Lanes by place. A place left out is 0")]
    public ImmutableDictionary<string, ImmutableArray<double>> Values { get; init; } = [];

    public ImmutableDictionary<string, Seq<MaterialPreset>> Rows { get; init; } = [];

    [Description("Fields that drive controls, by place, each with the number it holds beside them")]
    public ImmutableDictionary<string, JsonElement> Follows { get; init; } = [];
}

[Description("Stage, field or join, or a part they are made of")]
internal sealed record MaterialRecord(string Name, string Title, int Size) {
    [Description("None for a part, which no design lays by itself")]
    public Option<material_role> Role { get; init; }

    public string Meaning { get; init; } = "";
    public Option<parameter_subject> Subject { get; init; }
    public Seq<string> Synonyms { get; init; }

    [Description("Surfaces it takes, 0 for a field or a part")]
    public int Surfaces { get; init; }

    [Description("Meters a picture spans to show it")]
    public float Width { get; init; }

    [Description("Lanes a field gives")]
    public int Lanes { get; init; }

    public Seq<MaterialParameter> Parameters { get; init; }

    [Description("The first is the usual one")]
    public Seq<MaterialPreset> Presets { get; init; }

    internal Option<MaterialPreset> Preset(string name) => Presets.Find(preset => string.Equals(preset.Name, name, StringComparison.Ordinal));
}

[Description("Material or history of several stages, laid as one")]
internal sealed record MaterialChain(string Title, material_role Role) {
    public Option<string> Source { get; init; }
    public Seq<string> Synonyms { get; init; }
    public Option<Appearance> Appearance { get; init; }
}

[Description("What a library made of its own presets, in a file of its own")]
internal sealed record MaterialLooks {
    internal sealed record Look(Appearance Appearance, string Picture, ImmutableArray<double> Extent);

    [Description("Difference under which a measured picture holds two colors as one")]
    private const float Alike = 0.03f;

    [Description("Linear Rec.709 of what lies under each finish and wear")]
    public ImmutableArray<double> Ground { get; init; } = [];

    public ImmutableDictionary<string, ImmutableDictionary<string, Look>> Stages { get; init; } = [];
    public ImmutableDictionary<string, Look> Chains { get; init; } = [];

    internal static ListedMaterial On(ListedMaterial material, Option<MaterialLooks> looks, Func<MaterialLooks, Look?> look)
        => (from held in looks from found in Optional(look(held)) select material with {
            Appearance = held.Own(material.Role, found.Appearance),
            Picture = found.Extent is [var width, var height] ? (found.Picture, UnitsNet.Length.FromMeters(width), UnitsNet.Length.FromMeters(height))
                : throw new JsonException($"{found.Picture} covers {found.Extent.Length} lengths in place of a width and a height"),
        }).IfNone(material);

    [Description("Colors a finish or wear has of its own, none for one that shows the ground alone, as a clear glaze does")]
    private Option<Appearance> Own(Option<material_role> role, Appearance look)
        => (Ground, role.Exists(static held => held is material_role.finish or material_role.wear)) switch {
            ([_, _, _], true) when Palette.Of(MaterialParameter.Color.From(toArray(Ground))).Colors[0].Oklab is var under
                => Palette.Of(look.Palette.Colors.Filter(color => ShadingTypes.shading_oklab_difference(color.Oklab, under) >= Alike)
                    .Map(static color => (color.Color, (double)color.Share))).ToOption().Map(palette => look with { Palette = palette }),
            _ => look,
        };
}

// --- [LISTING]

[Description("What a library of shaders states about itself: the materials it can lay, and the presets of their parts")]
public sealed record MaterialListing {
    private static readonly JsonSerializerOptions s_json = new(JsonSerializerOptions.Strict) {
        AllowOutOfOrderMetadataProperties = true,
        UnmappedMemberHandling = JsonUnmappedMemberHandling.Skip,
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower,
        TypeInfoResolver = JsonTypeInfoResolver.Combine(LanguageExtJson.Instance, new DefaultJsonTypeInfoResolver()),
        Converters = { new JsonStringEnumConverter() },
    };

    private FrozenDictionary<string, MaterialRecord> _records = FrozenDictionary<string, MaterialRecord>.Empty;

    [JsonInclude] internal ImmutableArray<MaterialChannel> Channels { get; init; } = [];
    [JsonInclude] internal ImmutableDictionary<string, MaterialChain> Chains { get; init; } = [];

    [JsonInclude]
    internal Seq<MaterialRecord> Records {
        get;
        init => (field, _records) = (value, value.ToFrozenDictionary(static record => record.Name, StringComparer.Ordinal));
    }

    private Option<MaterialLooks> Looks { get; init; }

    // --- [READING]

    internal static ReadOnlyMemory<byte> Source { get; } = Embedded();

    [Description("That of the library every design can use, on every system and without its native part")]
    public static MaterialListing Current { get; } = Read(Source.Span);

    private static readonly FrozenDictionary<string, MaterialChannel> s_channels = Current.Channels.ToFrozenDictionary(static channel => channel.Exchange, StringComparer.Ordinal);

    internal static Option<MaterialChannel> Channel(string exchange) => Optional(s_channels.GetValueOrDefault(exchange));

    [Description("Reads what a library states about itself, with the file of looks it made of its presets where there is one. A preset that file leaves out has no look")]
    public static MaterialListing Read(ReadOnlySpan<byte> source, ReadOnlySpan<byte> looks = default)
        => Decoded<MaterialListing>(source) with { Looks = looks.IsEmpty ? None : Some(Decoded<MaterialLooks>(looks)) };

    private static T Decoded<T>(ReadOnlySpan<byte> source) => JsonSerializer.Deserialize<T>(source, s_json) ?? throw new JsonException(typeof(T).Name);

    private static byte[] Embedded() {
        using Stream listing = typeof(MaterialListing).Assembly.GetManifestResourceStream("materials.json") ?? throw new MissingManifestResourceException("materials.json");
        byte[] bytes = new byte[listing.Length];
        listing.ReadExactly(bytes);
        return bytes;
    }

    [Description("With what another states, a record or chain of it taking the place of the one of its name")]
    internal MaterialListing With(MaterialListing later)
        => this with { Records = Records.Filter(record => later.Record(record.Name).IsNone) + later.Records, Chains = Chains.SetItems(later.Chains) };

    public bool Equals(MaterialListing? other) => ReferenceEquals(this, other);

    public override int GetHashCode() => RuntimeHelpers.GetHashCode(this);

    // --- [MATERIALS]

    [Description("Every body, finish and wear, what forms a body first")]
    public Seq<ListedMaterial> Materials
        => toSeq((from record in Records
                  from role in record.Role.Filter(static role => role is material_role.substance or material_role.finish or material_role.wear).ToSeq()
                  from preset in record.Presets
                  select MaterialLooks.On(new ListedMaterial($"{record.Name}/{preset.Name}", preset.Title) {
                      Role = Some(role), Kind = record.Title, Source = preset.Source, Terms = preset.Synonyms, Appearance = preset.Appearance,
                      Design = Laid(new JsonObject { ["stage"] = record.Name, ["base"] = preset.Name }),
                  }, Looks, looks => looks.Stages.GetValueOrDefault(record.Name)?.GetValueOrDefault(preset.Name)))
            .Concat(toSeq(Chains).Map(chain => MaterialLooks.On(new ListedMaterial(chain.Key, chain.Value.Title) {
                Role = Some(chain.Value.Role), Source = chain.Value.Source, Terms = chain.Value.Synonyms, Appearance = chain.Value.Appearance, Design = Laid(new JsonObject { ["chain"] = chain.Key }),
            }, Looks, looks => looks.Chains.GetValueOrDefault(chain.Key))))
            .OrderBy(static material => material.Role != Some(material_role.substance))).Strict();

    private static string Laid(JsonObject stage) => new JsonObject { ["formed"] = new JsonArray(stage) }.ToJsonString();

    [Description("Presets of one record by its type, as every bond of material_bond, the usual one first")]
    public Seq<MaterialPreset<TRecord>> Presets<TRecord>() where TRecord : unmanaged
        => Record(typeof(TRecord).Name).ToSeq().Bind(static record => record.Presets).Map(preset => new MaterialPreset<TRecord>(preset.Name, this)).Strict();

    // --- [PLACES]

    internal Option<MaterialRecord> Record(string name) => _records.TryGetValue(name, out MaterialRecord? found) ? Some(found) : None;

    [Description("Every place inside a record in the order it states them, each part and array before what it holds. A list is one place, as a design says what it holds")]
    internal Seq<MaterialPlace> Places(MaterialRecord record) => Places(record, None, static (inner, _) => inner.Parameters, static place => place.Parameter.Count.IfNone(0));

    internal Seq<MaterialPlace> Places(
        MaterialRecord record, Option<MaterialPlace> within, Func<MaterialRecord, Option<MaterialPlace>, Seq<MaterialParameter>> members, Func<MaterialPlace, int> entries) {
        return members(record, within).Bind(parameter => Member(record, within, parameter, None) switch {
            { IsList: true } list => list.Cons(toSeq(Range(0, entries(list))).Bind(at => Held(Member(record, within, parameter, at)))),
            var member => Held(member),
        });

        Seq<MaterialPlace> Held(MaterialPlace place) => place.Cons(Inside(place.Parameter).ToSeq().Bind(inner => Places(inner, place, members, entries)));
    }

    [Description("Member of a size in bytes, at an offset from the start of the record")]
    internal Option<MaterialPlace> Place(MaterialRecord record, int offset, int size) => Reached(record, None, offset, size);

    [Description("Member at a path, as kiln.heat, corners[3].reach or color[2]")]
    internal Option<MaterialPlace> Place(MaterialRecord record, string path)
        => toSeq(path.Split('.')).FoldM((Within: Option<MaterialPlace>.None, Record: Some(record)), (held, step) => Stepped(held, step)).As().Bind(static held => held.Within);

    private Option<(Option<MaterialPlace> Within, Option<MaterialRecord> Record)> Stepped((Option<MaterialPlace> Within, Option<MaterialRecord> Record) held, string step)
        => from around in held.Record
           from named in step.IndexOf('[', StringComparison.Ordinal) switch {
               < 0 => Some((Name: step, At: Option<int>.None)),
               var bracket => parseInt(step[(bracket + 1)..^1]).Map(at => (Name: step[..bracket], At: Some(at))),
           }
           from parameter in around.Parameters.Find(member => string.Equals(member.Name, named.Name, StringComparison.Ordinal))
           select (Within: Some(Member(around, held.Within, parameter, named.At)), Record: Inside(parameter));

    private Option<MaterialPlace> Reached(MaterialRecord record, Option<MaterialPlace> within, int offset, int size)
        => from parameter in record.Parameters.Filter(member => member.Offset <= offset).Last
           let inside = offset - parameter.Offset
           let at = parameter switch {
               { Count.IsSome: true, Stride: var stride } => size <= stride ? Some(inside / stride) : None,
               MaterialParameter.Valued { Lanes: > 1 } valued when size <= valued.Scalar.Size => inside / valued.Scalar.Size,
               _ => Option<int>.None,
           }
           let left = inside - at.Filter(_ => parameter.Count.IsSome).IfNone(0) * parameter.Stride
           let member = Member(record, within, parameter, at)
           from place in Inside(parameter).Filter(inner => parameter is MaterialParameter.Part && (left > 0 || size < inner.Size))
               .Match(Some: inner => Reached(inner, member, left, size), None: () => Some(member))
           select place;

    [Description("Record of a part, or of the entries of a list")]
    internal Option<MaterialRecord> Inside(MaterialParameter parameter)
        => parameter switch {
            MaterialParameter.Part part => Record(part.Record),
            MaterialParameter.Rows rows => Record(rows.Record),
            MaterialParameter.Valued or MaterialParameter.Picture or MaterialParameter.Guide or MaterialParameter.Response => None,
        };

    private static MaterialPlace Member(MaterialRecord record, Option<MaterialPlace> within, MaterialParameter parameter, Option<int> at) {
        int start = within.Filter(static held => held.Parameter is not MaterialParameter.Rows).Map(static held => held.Offset).IfNone(0);
        int step = parameter.Repeats ? parameter.Stride : parameter is MaterialParameter.Valued valued ? valued.Scalar.Size : 0;
        return new MaterialPlace(parameter, start + parameter.Offset + at.IfNone(0) * step) {
            Within = within,
            Entry = at.Filter(_ => parameter.Repeats),
            Lane = at.Filter(_ => !parameter.Repeats),
            Subject = parameter.Subject || record.Subject || within.Bind(static held => held.Subject),
        };
    }

    // --- [VALUES]

    private static readonly Func<(MaterialListing Listing, string Record, string Preset), (byte[] Bytes, Seq<byte[]> Rows)> s_values
        = memoUnsafe<(MaterialListing Listing, string Record, string Preset), (byte[] Bytes, Seq<byte[]> Rows)>(static key =>
            (from record in key.Listing.Record(key.Record) from preset in record.Preset(key.Preset) select key.Listing.Stored(record, preset))
                .IfNone(() => throw new MissingManifestResourceException($"{key.Record}/{key.Preset}")));

    [Description("The lists it points to stay where they are for the life of the process")]
    internal TRecord Value<TRecord>(string preset) where TRecord : unmanaged => MemoryMarshal.Read<TRecord>(s_values((this, typeof(TRecord).Name, preset)).Bytes);

    private (byte[] Bytes, Seq<byte[]> Rows) Stored(MaterialRecord record, MaterialPreset preset) {
        byte[] bytes = new byte[record.Size];
        _ = (toSeq(preset.Values).Map(static value => (value.Key, Lanes: value.Value)) + toSeq(preset.Follows).Choose(static following => Held(following.Value).Map(lanes => (following.Key, Lanes: lanes))))
            .Iter(value => Place(record, value.Key).Iter(place => place.Write(value.Lanes.AsSpan(), bytes)));
        return (bytes, toSeq(preset.Rows).Bind(list =>
            from place in Place(record, list.Key).ToSeq()
            from row in Inside(place.Parameter).ToSeq()
            from held in Listed(row, list.Value, bytes.AsMemory(place.Offset))
            select held).Strict());
    }

    private static Option<ImmutableArray<double>> Held(JsonElement following)
        => following.TryGetProperty("value", out JsonElement value) switch {
            true when value.ValueKind is JsonValueKind.Array => Some<ImmutableArray<double>>([.. value.EnumerateArray().Select(static lane => lane.GetDouble())]),
            true when value.ValueKind is JsonValueKind.Number => Some<ImmutableArray<double>>([value.GetDouble()]),
            _ => None,
        };

    private unsafe Seq<byte[]> Listed(MaterialRecord row, Seq<MaterialPreset> entries, Memory<byte> slot) {
        Seq<(byte[] Bytes, Seq<byte[]> Rows)> stored = entries.Map(entry => Stored(row, entry)).Strict();
        byte[] list = GC.AllocateUninitializedArray<byte>(stored.Count * row.Size, pinned: true);
        _ = stored.Map(static (entry, index) => (entry.Bytes, Index: index)).Iter(entry => entry.Bytes.CopyTo(list, entry.Index * row.Size));
        MemoryMarshal.Write(slot.Span, (nint)Unsafe.AsPointer(ref MemoryMarshal.GetArrayDataReference(list)));
        MemoryMarshal.Write(slot.Span[sizeof(nint)..], (uint)stored.Count);
        return list.Cons(stored.Bind(static entry => entry.Rows));
    }
}
