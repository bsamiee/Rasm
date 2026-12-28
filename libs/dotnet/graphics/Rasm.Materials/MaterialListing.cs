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
using Rasm.Editing.Quantities;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;
using Rasm.Materials.Maps;
using Rasm.Traversals;
using Wacton.Unicolour;

namespace Rasm.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record TexelChannel(
    MaterialProperty Property, string Name, string Title, string Exchange, Seq<string> Inputs, bool Color, bool Derived, Seq<MaterialProperty> Sources,
    material_transform Transform, int Lanes, parameter_unit Unit, string Code, float Least, float Most, string Meaning, Seq<float> Unformed) {
    internal bool Covers(TexelChannel other) => other.Property != Property && Property <= other.Property && (int)other.Property + other.Lanes <= (int)Property + Lanes;
}

// --- [MATERIALS]

[Description("What a library can lay by itself: a body, a finish or a wear over one, or several layers laid as one. A caller states materials of their own in the same form")]
public sealed record ListedMaterial([property: Description("Tells it from every other of its library. A file or an order can keep it")] string Name, string Title) {
    [Description("What it does in a design, none for a material of the caller")]
    public Option<MaterialRole> Role { get; init; }

    [Description("What it is one of, as Fired clay, none for several layers")]
    public Option<string> Kind { get; init; }

    [Description("What it belongs to, as ceramics or stone")]
    public Option<string> Family { get; init; }

    [Description("Where its numbers come from")]
    public Option<string> Source { get; init; }

    [Description("Other words it is found by: names of the trade in any language, tags, a note or the name of its folder")]
    public Seq<string> Terms { get; init; }

    [Description("How it looks at its own width. A finish or wear has the colors it brings, and none where it only shows what lies under it")]
    public Option<PictureAppearance> Appearance { get; init; }

    [Description("Its base color without light, which repeats at all four edges: the name of a file in the folder named after the file of looks, and the real size of what it covers")]
    public Option<(string File, UnitsNet.Length Width, UnitsNet.Length Height)> Picture { get; init; }

    [Description("Text of its design, none for a material that has a name alone")]
    public Option<string> Design { get; init; }

    [Description("Where a design takes it over the body it has, none for a body of its own")]
    public Option<StageList> List => Role.Bind(static role => role switch {
        MaterialRole.Finish => Some(StageList.Formed),
        MaterialRole.Wear => Some(StageList.Weathered),
        MaterialRole.Part or MaterialRole.Substance or MaterialRole.Join or MaterialRole.Field => None,
    });

    [Description("The material as a design to edit, save and form")]
    public Fin<MaterialDesign> Open(MaterialLibrary? library = null) => Design.ToFin(Fault.Of(MaterialReason.Missing, Title)).Bind(text => MaterialDesign.Read(text, library));
}

[Description("Named values of one record, as a bond or a clay. A design started from it keeps the name")]
public sealed record MaterialPreset {
    [JsonInclude] public string Name { get; internal init; } = "";
    [JsonInclude] public string Title { get; internal init; } = "";
    [JsonInclude] public Option<string> Family { get; internal init; }

    [Description("Where its numbers come from")]
    [JsonInclude]
    public Option<string> Source { get; internal init; }

    [Description("Other names of the trade, in any language")]
    [JsonInclude]
    public Seq<string> Synonyms { get; internal init; }

    [JsonInclude] internal Option<PictureAppearance> Appearance { get; init; }

    [Description("What a chain of several stages does in a design, none for the preset of a record, which does what the record does")]
    [JsonInclude]
    internal Option<MaterialRole> Role { get; init; }

    [Description("Lanes by place. A place left out is 0")]
    [JsonInclude]
    internal ImmutableDictionary<string, ImmutableArray<double>> Values { get; init; } = [];

    [Description("Fields that drive controls, by place, each with the number it holds beside them")]
    [JsonInclude]
    internal ImmutableDictionary<string, JsonElement> Follows { get; init; } = [];

    [JsonInclude] internal ImmutableDictionary<string, Seq<MaterialPreset>> Rows { get; init; } = [];

    [Description("None for a chain and for an entry of a list, which have the same form")]
    internal Option<(MaterialListing Listing, string Record)> Origin { get; init; }

    internal string Record => MaterialLibrary.Text(Origin.Map(static held => held.Record));

    [JsonConstructor]
    internal MaterialPreset() { }

    [Description("A number, a part or a list it gives, named by its member, none where it is of another record. A field or curve that drives a control stands in the preset alone")]
    public Option<T> Read<TRecord, T>(MaterialMember<TRecord, T> member) where TRecord : unmanaged where T : unmanaged => Value<TRecord>().Map(record => member(ref record));

    [Description("The lists it points to stay where they are for the life of the process")]
    internal Option<TRecord> Value<TRecord>() where TRecord : unmanaged
        => Origin.Filter(static held => string.Equals(held.Record, typeof(TRecord).Name, StringComparison.Ordinal)).Bind(held => held.Listing.Value<TRecord>(Name));

    [Description("The place where it holds the record of this preset, refused where it holds another")]
    internal Fin<string> Fits(string record, string place)
        => Fault.Unless(string.Equals(Record, record, StringComparison.Ordinal), MaterialReason.Unfit, new MaterialRefusal(place)).Map(_ => place);

    public bool Equals(MaterialPreset? other)
        => ReferenceEquals(this, other)
            || (Origin.IsSome && other is { Origin.IsSome: true } && string.Equals(Record, other.Record, StringComparison.Ordinal) && string.Equals(Name, other.Name, StringComparison.Ordinal));

    public override int GetHashCode() => Name.GetHashCode(StringComparison.Ordinal);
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

        internal bool Whole => Scalar is not (parameter_scalar.float32 or parameter_scalar.float16);

        internal Arr<double> Read(ReadOnlySpan<byte> at, int count) {
            double[] lanes = new double[count];
            ignore(Scalar switch {
                parameter_scalar.float32 => Converted<float, double>(MemoryMarshal.Cast<byte, float>(at)[..count], lanes),
                parameter_scalar.uint32 => Converted<uint, double>(MemoryMarshal.Cast<byte, uint>(at)[..count], lanes),
                parameter_scalar.int32 => Converted<int, double>(MemoryMarshal.Cast<byte, int>(at)[..count], lanes),
                parameter_scalar.uint16 => Converted<ushort, double>(MemoryMarshal.Cast<byte, ushort>(at)[..count], lanes),
                parameter_scalar.uint8 => Converted<byte, double>(at[..count], lanes),
                parameter_scalar.float16 => Converted<Half, double>(MemoryMarshal.Cast<byte, Half>(at)[..count], lanes),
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
                parameter_scalar.float16 => Converted(lanes, MemoryMarshal.Cast<byte, Half>(at)),
            };

        private static Unit Converted<TFrom, TTo>(ReadOnlySpan<TFrom> from, Span<TTo> to) where TFrom : unmanaged, INumberBase<TFrom> where TTo : unmanaged, INumberBase<TTo> {
            TensorPrimitives.ConvertTruncating(from, to);
            return unit;
        }

        [Description("""
            The values a part of the usual range away, every one of them to the side with more room, and the times such a move goes into the range.
            A count, a choice and a draw take the next value. None where the control has no other
            """)]
        internal Option<(Seq<Seq<double>> Values, double Times)> Moved(Seq<Seq<double>> held, double part) {
            Option<(Seq<Seq<double>> Values, double Times)> moved = this switch {
                Word => None,
                Choice { Cases: var cases, Flags: var flags } => Some((Each(value => Next(cases, flags, (long)value)), 1d)),
                Entry or Surface or Field or Number { Seed: true } => Some((Each(static value => value > 0d ? value - 1d : value + 1d), 1d)),
                Color color when held.ForAll(static lanes => lanes.Count >= 3) => Some((Lit(color), 1d / part)),
                Color or Number => Some((Shifted(), Whole ? 1d : 1d / part)),
            };
            return moved.Filter(found => found.Values != held);

            Seq<Seq<double>> Each(Func<double, double> next) => held.Map(lanes => lanes.Map(next).Strict()).Strict();

            double Within(double value) => double.Clamp(value, Least.IfNone(double.NegativeInfinity), Most.IfNone(double.PositiveInfinity));

            Seq<Seq<double>> Shifted() {
                (double low, double high) = (Low.IfNone(double.NegativeInfinity), High.IfNone(double.PositiveInfinity));
                Seq<double> steps = held[0].Map((_, lane) => {
                    double mean = Enumerable.Average(held, lanes => lanes[lane]);
                    double range = double.IsFinite(high - low) ? high - low : double.Max(1d, double.Abs(mean));
                    return (Whole ? 1d : part * range) * (mean > (low + high) / 2d ? -1d : 1d);
                }).Strict();
                return held.Map(lanes => lanes.Zip(steps, (value, step) => Within(value + step)).Strict()).Strict();
            }

            Seq<Seq<double>> Lit(Color color) {
                Seq<Unicolour> tones = held.Map(static lanes => Color.From(toArray(lanes))).Strict();
                double step = Enumerable.Average(tones, static tone => tone.Oklab.L) > 0.5d ? -part : part;
                return tones.Map(tone => toSeq(color.To(new Unicolour(tone.Configuration, ColourSpace.Oklab, tone.Oklab.L + step, tone.Oklab.A, tone.Oklab.B, tone.Alpha.A)))
                    .Map(Within).Strict()).Strict();
            }

            static double Next(Seq<MaterialCase> cases, bool several, long value) {
                long first = cases.Head.Map(static held => held.Value).IfNone(value);
                return several
                    ? cases.Find(held => (value & held.Value) != held.Value).Map(held => value | held.Value).IfNone(value & ~first)
                    : cases.Find(held => held.Value > value).Map(static held => held.Value).IfNone(first);
            }
        }
    }

    internal sealed record Number : Valued {
        public bool ColorSpread { get; init; }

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

    internal sealed record Choice(Seq<MaterialCase> Cases) : Valued {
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
    internal sealed record Rows([property: JsonPropertyName("part")] string Record) : MaterialParameter;
    internal sealed record Picture : MaterialParameter;
    internal sealed record Guide : MaterialParameter;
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

    internal string Label => Entry.Map(at => string.Create(CultureInfo.InvariantCulture, $"{Parameter.Title} {at + 1}")).IfNone(Parameter.Title);

    [Description("Every part and entry that holds it, the nearest first")]
    public Seq<MaterialPlace> Around => Within.Map(static held => held.Cons(held.Around)).IfNone([]);

    [Description("The whole of a list or an array, and no entry of it")]
    public bool IsList => Parameter.Repeats && Entry.IsNone;

    public Option<Arr<double>> Read(ReadOnlySpan<byte> record)
        => Parameter is MaterialParameter.Valued valued ? Some(valued.Read(record[Offset..], Lane.IsSome ? 1 : valued.Lanes)) : None;

    public Unit Write(ReadOnlySpan<double> lanes, Span<byte> record)
        => Parameter is MaterialParameter.Valued valued ? valued.Write(lanes, record[Offset..]) : unit;
}

// --- [RECORDS]

[Description("Stage, field or join, or a part they are made of")]
internal sealed record MaterialRecord(string Name, string Title, int Size) {
    [Description("None for a part, which no design lays by itself")]
    public Option<MaterialRole> Role { get; init; }

    public string Meaning { get; init; } = "";
    public Option<string> Family { get; init; }
    public Option<parameter_subject> Subject { get; init; }
    public Seq<string> Synonyms { get; init; }

    [Description("Surfaces it takes, 0 for a field or a part")]
    public int Surfaces { get; init; }

    [Description("Meters a picture spans to show it")]
    public float Width { get; init; }

    public int Lanes { get; init; }
    public Seq<MaterialParameter> Parameters { get; init; }
    public Seq<MaterialPreset> Presets { get; init; }

    internal Option<MaterialPreset> Preset(string name) => Presets.Find(preset => string.Equals(preset.Name, name, StringComparison.Ordinal));
}

[Description("Pictures a library made of its own presets, each measured, and what lay under the finishes and wears")]
internal sealed record MaterialLooks {
    internal sealed record Look(PictureAppearance Appearance, string Picture, ImmutableArray<double> Extent);

    [Description("Difference under which a measured picture holds two colors as one")]
    private const float Alike = 0.03f;

    [Description("Linear Rec.709")]
    public ImmutableArray<double> Ground { get; init; } = [];

    public ImmutableDictionary<string, ImmutableDictionary<string, Look>> Stages { get; init; } = [];
    public ImmutableDictionary<string, Look> Chains { get; init; } = [];

    [Description("Colors a finish or wear has of its own, none for one that shows the ground alone, as a clear glaze does")]
    internal Option<PictureAppearance> Own(Option<MaterialRole> role, PictureAppearance look)
        => (Ground, role.Exists(static held => held is MaterialRole.Finish or MaterialRole.Wear)) switch {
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
        Converters = { new JsonStringEnumConverter(JsonNamingPolicy.SnakeCaseLower) },
    };

    private readonly FrozenDictionary<string, MaterialRecord> _records = FrozenDictionary<string, MaterialRecord>.Empty;

    [JsonInclude] internal ImmutableArray<TexelChannel> Channels { get; init; } = [];
    [JsonInclude] internal ImmutableDictionary<string, MaterialPreset> Chains { get; init; } = [];
    [JsonInclude]
    internal ImmutableDictionary<string, ImmutableArray<double>> Deviations {
        get;
        init {
            field = value;
            MeasuredSpreads = toSeq(value.Where(static pair => pair.Value.Any(static lane => lane > 0d)).Select(static pair => pair.Key).Order(StringComparer.Ordinal)).Strict();
        }
    } = [];

    [JsonInclude]
    internal Seq<MaterialRecord> Records {
        get;
        init {
            field = value.Map(record => record with { Presets = record.Presets.Map(preset => preset with { Origin = Some((this, record.Name)) }).Strict() }).Strict();
            _records = field.ToFrozenDictionary(static record => record.Name, StringComparer.Ordinal);
        }
    }

    private MaterialLooks Looks { get; init; } = new();

    [Description("Changes with anything the library states, so what was made from it can tell whether it is of this one")]
    public string Digest { get; init; } = "";

    // --- [READING]

    internal static ReadOnlyMemory<byte> Source { get; } = Embedded();

    [Description("That of the library every design can use, on every system and without its native part")]
    public static MaterialListing Current { get; } = Read(Source.Span, Beside());

    private static byte[] Beside() {
        string file = Path.Combine(Path.GetDirectoryName(typeof(MaterialListing).Assembly.Location) ?? AppContext.BaseDirectory, "rasm-materials-looks.json");
        return File.Exists(file) ? File.ReadAllBytes(file) : [];
    }

    [Description("Property by the name files give it")]
    internal static Option<TexelChannel> Channel(string exchange) => toSeq(Current.Channels).Find(channel => string.Equals(channel.Exchange, exchange, StringComparison.Ordinal));

    [Description("Reads what a library states about itself, with the file of looks it made of its presets where there is one. A preset that file leaves out has no look")]
    public static MaterialListing Read(ReadOnlySpan<byte> source, ReadOnlySpan<byte> looks = default)
        => Decoded<MaterialListing>(source) with { Looks = looks.IsEmpty ? new() : Decoded<MaterialLooks>(looks) };

    private static T Decoded<T>(ReadOnlySpan<byte> source) => JsonSerializer.Deserialize<T>(source, s_json) ?? throw new JsonException(typeof(T).Name);

    private static byte[] Embedded() {
        using Stream listing = typeof(MaterialListing).Assembly.GetManifestResourceStream("materials.json") ?? throw new MissingManifestResourceException("materials.json");
        byte[] bytes = new byte[listing.Length];
        listing.ReadExactly(bytes);
        return bytes;
    }

    [Description("With what another states, a record or chain of it taking the place of the one of its name")]
    internal MaterialListing With(MaterialListing later)
        => this with {
            Records = Records.Filter(record => later.Record(record.Name).IsNone) + later.Records,
            Chains = Chains.SetItems(later.Chains),
            Deviations = Deviations.SetItems(later.Deviations),
        };

    public bool Equals(MaterialListing? other) => ReferenceEquals(this, other);

    public override int GetHashCode() => RuntimeHelpers.GetHashCode(this);

    // --- [SCENES]

    [Description("Units, limits and usual ranges of the surroundings of a scene, including the backdrop")]
    public Seq<(string Path, string Title, string Help, Scale Scale)> Surroundings => Scales<material_light_sources>();

    [Description("Units, limits and usual ranges of a strand at its control points and of the fiber that lights it")]
    public Seq<(string Path, string Title, string Help, Scale Scale)> Strands => Scales<material_strand_point>() + Scales<shading_surface_fiber>();

    [Description("Units, limits and usual ranges of the sampling of a scene, by the name of each setting")]
    public Seq<(string Path, string Title, string Help, Scale Scale)> Sampling => Scales<material_sampling>();

    private Seq<(string Path, string Title, string Help, Scale Scale)> Scales<T>() where T : unmanaged
        => Record(typeof(T).Name).ToSeq().Bind(Places).Filter(static place => !place.IsList && place.Parameter is MaterialParameter.Number or MaterialParameter.Color)
            .Map(static place => (place.Path, place.Title, place.Parameter.Meaning, MaterialEditor.Scaled(place.Parameter, place.Parameter is MaterialParameter.Valued { Whole: true }))).Strict();

    // --- [MATERIALS]

    [Description("Names of measured colors whose samples vary, for controls that set how far the color of each piece strays")]
    public Seq<string> MeasuredSpreads { get; private init; }

    [Description("Every body, finish and wear, what forms a body first")]
    public Seq<ListedMaterial> Materials
        => toSeq((Stages(static role => role is MaterialRole.Substance or MaterialRole.Finish or MaterialRole.Wear, static (_, stage) => Formed(stage))
                + toSeq(Chains).Map(chain => Listed(chain.Value, chain.Key, chain.Value.Role, (None, chain.Value.Family), Formed(new JsonObject { ["chain"] = chain.Key }), Looks.Chains.GetValueOrDefault(chain.Key))))
            .OrderBy(static material => material.Role != Some(MaterialRole.Substance))).Strict();

    [Description("Every field that controls can follow, each a design that holds it alone, to be laid with the fields of another")]
    public Seq<ListedMaterial> Fields
        => Stages(static role => role is MaterialRole.Field, static (preset, stage) => new JsonObject { ["formed"] = new JsonArray(), ["fields"] = new JsonObject { [preset.Name.Replace('_', ' ')] = stage } });

    private Seq<ListedMaterial> Stages(Func<MaterialRole, bool> fits, Func<MaterialPreset, JsonObject, JsonObject> laid)
        => (from record in Records
            from role in record.Role.Filter(fits).ToSeq()
            from preset in record.Presets
            select Listed(preset, $"{record.Name}/{preset.Name}", role, (record.Title, record.Family), laid(preset, new JsonObject { ["stage"] = record.Name, ["base"] = preset.Name }),
                Looks.Stages.GetValueOrDefault(record.Name)?.GetValueOrDefault(preset.Name))).Strict();

    private static JsonObject Formed(JsonObject stage) => new() { ["formed"] = new JsonArray(stage) };

    private ListedMaterial Listed(MaterialPreset stated, string name, Option<MaterialRole> role, (Option<string> Kind, Option<string> Family) held, JsonObject design, MaterialLooks.Look? look)
        => new(name, stated.Title) {
            Role = role, Kind = held.Kind, Family = held.Family, Source = stated.Source, Terms = stated.Synonyms, Design = design.ToJsonString(),
            Appearance = look is null ? stated.Appearance : Looks.Own(role, look.Appearance),
            Picture = look is { Picture: var file, Extent: [var width, var height] } ? Some((file, UnitsNet.Length.FromMeters(width), UnitsNet.Length.FromMeters(height))) : None,
        };

    [Description("The usual one first")]
    internal Seq<MaterialPreset> Presets<TRecord>() where TRecord : unmanaged => Record(typeof(TRecord).Name).Map(static record => record.Presets).IfNone([]);

    [Description("One it does not hold, as of an earlier version, has its name alone")]
    internal MaterialPreset Preset(string record, string name)
        => Record(record).Bind(held => held.Preset(name)).IfNone(() => new MaterialPreset { Name = name, Title = name, Origin = Some((this, record)) });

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
    internal Option<MaterialPlace> Place(MaterialRecord record, int offset, int size, Option<MaterialPlace> within = default)
        => from parameter in record.Parameters.Filter(member => member.Offset <= offset).Last
           let inside = offset - parameter.Offset
           let at = parameter switch {
               { Count.IsSome: true, Stride: var stride } => size <= stride ? Some(inside / stride) : None,
               MaterialParameter.Valued { Lanes: > 1 } valued when size <= valued.Scalar.Size => inside / valued.Scalar.Size,
               MaterialParameter.Valued or MaterialParameter.Part or MaterialParameter.Rows or MaterialParameter.Picture or MaterialParameter.Guide or MaterialParameter.Response => Option<int>.None,
           }
           let left = inside - at.Filter(_ => parameter.Count.IsSome).IfNone(0) * parameter.Stride
           let member = Member(record, within, parameter, at)
           from place in Inside(parameter).Filter(inner => parameter is MaterialParameter.Part && (left > 0 || size < inner.Size))
               .Match(Some: inner => Place(inner, left, size, member), None: () => Some(member))
           select place;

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

    private static readonly Func<(MaterialListing Listing, string Record, string Preset), Option<(byte[] Bytes, Seq<byte[]> Rows)>> s_values
        = memoUnsafe<(MaterialListing Listing, string Record, string Preset), Option<(byte[] Bytes, Seq<byte[]> Rows)>>(static key =>
            from record in key.Listing.Record(key.Record) from preset in record.Preset(key.Preset) select key.Listing.Stored(record, preset));

    internal Option<TRecord> Value<TRecord>(string preset) where TRecord : unmanaged => s_values((this, typeof(TRecord).Name, preset)).Map(static held => MemoryMarshal.Read<TRecord>(held.Bytes));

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
