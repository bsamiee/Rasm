using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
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

public sealed record ListedMaterial(string Name, string Title) {
    public Option<MaterialRole> Role { get; init; }

    public Option<string> Kind { get; init; }

    public Option<string> Family { get; init; }

    public Option<string> Source { get; init; }

    public Seq<string> Terms { get; init; }

    public Option<PictureAppearance> Appearance { get; init; }

    public Option<(string File, UnitsNet.Length Width, UnitsNet.Length Height)> Picture { get; init; }

    public Option<string> Design { get; init; }

    public Option<StageList> List => Role.Bind(static role => role switch {
        MaterialRole.Finish => Some(StageList.Formed),
        MaterialRole.Wear => Some(StageList.Weathered),
        MaterialRole.Part or MaterialRole.Substance or MaterialRole.Join or MaterialRole.Field => None,
    });

    public Fin<MaterialDesign> Open(MaterialLibrary? library = null) => Design.ToFin(Fault.Of(MaterialReason.Missing, Title)).Bind(text => MaterialDesign.Read(text, library));
}

public sealed record MaterialPreset {
    [JsonInclude] public string Name { get; internal init; } = "";
    [JsonInclude] public string Title { get; internal init; } = "";
    [JsonInclude] public Option<string> Family { get; internal init; }

    [JsonInclude]
    public Option<string> Source { get; internal init; }

    [JsonInclude]
    public Seq<string> Synonyms { get; internal init; }

    [JsonInclude] internal Option<PictureAppearance> Appearance { get; init; }

    [JsonInclude]
    internal Option<MaterialRole> Role { get; init; }

    [JsonInclude]
    internal ImmutableDictionary<string, ImmutableArray<double>> Values { get; init; } = [];

    [JsonInclude]
    internal ImmutableDictionary<string, JsonElement> Follows { get; init; } = [];

    [JsonInclude] internal ImmutableDictionary<string, Seq<MaterialPreset>> Rows { get; init; } = [];

    internal Option<(MaterialListing Listing, string Record)> Origin { get; init; }

    internal string Record => MaterialLibrary.Text(Origin.Map(static held => held.Record));

    [JsonConstructor]
    internal MaterialPreset() { }

    public Option<T> Read<TRecord, T>(MaterialMember<TRecord, T> member) where TRecord : unmanaged where T : unmanaged => Value<TRecord>().Map(record => member(ref record));

    internal Option<TRecord> Value<TRecord>() where TRecord : unmanaged
        => Origin.Filter(static held => string.Equals(held.Record, typeof(TRecord).Name, StringComparison.Ordinal)).Bind(held => held.Listing.Value<TRecord>(Name));

    internal Fin<string> Fits(string record, string place)
        => Fault.Unless(string.Equals(Record, record, StringComparison.Ordinal), MaterialReason.Unfit, new MaterialRefusal(place)).Map(_ => place);

    public bool Equals([NotNullWhen(true)] MaterialPreset? other)
        => ReferenceEquals(this, other)
            || (Origin.IsSome && other is { Origin.IsSome: true } && string.Equals(Record, other.Record, StringComparison.Ordinal) && string.Equals(Name, other.Name, StringComparison.Ordinal));

    public override int GetHashCode() => Name.GetHashCode(StringComparison.Ordinal);
}

public sealed record MaterialCase(string Name, string Title) {
    public string Meaning { get; init; } = "";

    [JsonInclude] internal long Value { get; init; }
}

// --- [CONTROLS]

internal sealed record MaterialCondition(string Path, string Case);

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
    internal closed record Valued : MaterialParameter {
        public parameter_scalar Scalar { get; init; }
        public Seq<string> LaneNames { get; init; }

        public bool PerPiece { get; init; }

        internal bool Whole => Scalar is not (parameter_scalar.float32 or parameter_scalar.float16);

        internal Seq<double> Read(ReadOnlySpan<byte> at, int count) {
            double[] lanes = new double[count];
            ignore(Scalar switch {
                parameter_scalar.float32 => Converted(MemoryMarshal.Cast<byte, float>(at)[..count], lanes),
                parameter_scalar.uint32 => Converted(MemoryMarshal.Cast<byte, uint>(at)[..count], lanes),
                parameter_scalar.int32 => Converted(MemoryMarshal.Cast<byte, int>(at)[..count], lanes),
                parameter_scalar.uint16 => Converted(MemoryMarshal.Cast<byte, ushort>(at)[..count], lanes),
                parameter_scalar.uint8 => Converted(at[..count], lanes),
                parameter_scalar.float16 => Converted(MemoryMarshal.Cast<byte, Half>(at)[..count], lanes),
            });
            return toSeq(lanes);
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

        internal Option<(Seq<Seq<double>> Values, double Times)> Moved(Seq<Seq<double>> held, double part) {
            Option<(Seq<Seq<double>> Values, double Times)> moved = this switch {
                Word => None,
                Choice choice => Some((Each(value => choice.Next((long)value)), 1d)),
                Entry or Surface or Field or Number { Seed: true } => Some((Each(static value => value > 0d ? value - 1d : value + 1d), 1d)),
                Color when held.ForAll(static lanes => lanes.Count >= 3) => Some((Lit(), 1d / part)),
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

            Seq<Seq<double>> Lit() {
                Seq<Unicolour> tones = held.Map(Color.From).Strict();
                double step = Enumerable.Average(tones, static tone => tone.Oklab.L) > 0.5d ? -part : part;
                return tones.Map(tone => Color.To(new Unicolour(tone.Configuration, ColourSpace.Oklab, tone.Oklab.L + step, tone.Oklab.A, tone.Oklab.B, tone.Alpha.A), Lanes)
                    .Map(Within).Strict()).Strict();
            }
        }
    }

    internal sealed record Number : Valued {
        public bool ColorSpread { get; init; }

        public bool Share { get; init; }

        public bool Seed { get; init; }
    }

    internal sealed record Color : Valued {
        public static Unicolour From(Seq<double> lanes)
            => new(Gamut.StandardRgb.Configuration, ColourSpace.RgbLinear, lanes[0], lanes[1], lanes[2], lanes.At(3).IfNone(1d));

        public static Seq<double> To(Unicolour color, int lanes) => Gamut.StandardRgb.Linear(color) switch {
            var rgb when lanes is 4 => [rgb.X, rgb.Y, rgb.Z, rgb.W],
            var rgb => [rgb.X, rgb.Y, rgb.Z],
        };
    }

    internal sealed record Choice(Seq<MaterialCase> Cases) : Valued {
        public bool Flags { get; init; }

        internal Seq<MaterialCase> Switches => Cases.Filter(static held => held.Value is not 0L);

        internal string Named(long bits) {
            Seq<MaterialCase> named = Cases.Find(held => held.Value == bits).Match(Some: static held => Seq(held), None: () => Switches.Filter(held => (bits & held.Value) == held.Value).Strict());
            return named.Fold(0L, static (value, held) => value | held.Value) == bits ? string.Join(", ", named.Map(static held => held.Title)) : bits.ToString(CultureInfo.InvariantCulture);
        }

        internal long Next(long value)
            => (Flags ? (Switches.Map(held => value | held.Value) + Switches.Map(held => value & ~held.Value))
                    .Find(next => next != value && Least.ForAll(low => next >= low) && Most.ForAll(high => next <= high))
                : (Cases.Find(held => held.Value > value) || Cases.Head).Map(static held => held.Value)).IfNone(value);
    }

    internal sealed record Entry([property: JsonPropertyName("part")] string List) : Valued;

    internal sealed record Surface : Valued;

    internal sealed record Field : Valued;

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

    public bool Supplied { get; init; }

    public Option<string> Counts { get; init; }

    public Option<MaterialCondition> When { get; init; }

    public Option<int> Count { get; init; }

    public int Stride { get; init; }

    public int Lanes { get; init; }
    public parameter_unit Unit { get; init; }

    public string Code { get; init; } = "";

    public Option<double> Least { get; init; }
    public Option<double> Most { get; init; }
    public Option<double> UsualLeast { get; init; }
    public Option<double> UsualMost { get; init; }

    internal Option<double> Low => UsualLeast || Least;
    internal Option<double> High => UsualMost || Most;

    internal bool Repeats => this is Rows || Count.IsSome;
}

internal sealed record MaterialPlace(MaterialRecord Record, MaterialParameter Parameter, Option<MaterialPlace> Within, Option<int> Index = default) {
    public int Offset { get; } = Within.Filter(static held => held.Parameter is not MaterialParameter.Rows).Map(static held => held.Offset).IfNone(0)
        + Parameter.Offset + Index.IfNone(0) * (Parameter.Repeats ? Parameter.Stride : Parameter is MaterialParameter.Valued valued ? valued.Scalar.Size : 0);

    public Option<int> Entry => Parameter.Repeats ? Index : None;

    public Option<int> Lane => Parameter.Repeats ? None : Index;

    public Option<parameter_subject> Subject { get; } = Parameter.Subject || Record.Subject || Within.Bind(static held => held.Subject);

    public string Path => Within.Map(static held => $"{held.Path}.").IfNone("") + Parameter.Name
        + Index.Map(static at => string.Create(CultureInfo.InvariantCulture, $"[{at}]")).IfNone("");

    public string Title => Within.Map(held => $"{held.Label} {char.ToLowerInvariant(Label[0])}{Label[1..]}").IfNone(Label);

    internal string Label => Entry.Map(at => string.Create(CultureInfo.InvariantCulture, $"{Parameter.Title} {at + 1}")).IfNone(Parameter.Title);

    public Seq<MaterialPlace> Around => Within.Map(static held => held.Cons(held.Around)).IfNone([]);

    public bool IsList => Parameter.Repeats && Entry.IsNone;

    internal int Lanes => Lane.IsSome ? 1 : Parameter.Lanes;

    internal MaterialPlace At(int index) => new(Record, Parameter, Within, index);

    public Option<Seq<double>> Read(ReadOnlySpan<byte> record)
        => Parameter is MaterialParameter.Valued valued ? Some(valued.Read(record[Offset..], Lanes)) : None;

    public Unit Write(ReadOnlySpan<double> lanes, Span<byte> record)
        => Parameter is MaterialParameter.Valued valued ? valued.Write(lanes, record[Offset..]) : unit;
}

// --- [RECORDS]

internal sealed record MaterialRecord(string Name, string Title, int Size) {
    public Option<MaterialRole> Role { get; init; }

    public string Meaning { get; init; } = "";
    public Option<string> Family { get; init; }
    public Option<parameter_subject> Subject { get; init; }
    public Seq<string> Synonyms { get; init; }

    public int Surfaces { get; init; }

    public float Width { get; init; }

    public int Lanes { get; init; }
    public Seq<MaterialParameter> Parameters { get; init; }
    public Seq<MaterialPreset> Presets { get; init; }

    internal Option<MaterialPreset> Preset(string name) => Presets.Find(preset => string.Equals(preset.Name, name, StringComparison.Ordinal));

    internal Seq<MaterialPlace> Members(Option<MaterialPlace> within) => Parameters.Map(parameter => new MaterialPlace(this, parameter, within));
}

internal sealed record MaterialLooks {
    internal sealed record Look(PictureAppearance Appearance, string Picture, ImmutableArray<double> Extent);

    private const float Alike = 0.03f;

    public ImmutableArray<double> Ground { get; init; } = [];

    public ImmutableDictionary<string, ImmutableDictionary<string, Look>> Stages { get; init; } = [];
    public ImmutableDictionary<string, Look> Chains { get; init; } = [];

    internal Option<PictureAppearance> Own(Option<MaterialRole> role, PictureAppearance look)
        => (Ground, role.Exists(static held => held is MaterialRole.Finish or MaterialRole.Wear)) switch {
            ([_, _, _], true) when Palette.Of(MaterialParameter.Color.From(toSeq(Ground))).Colors[0].Oklab is var under
                => Palette.Of(look.Palette.Colors.Filter(color => ShadingTypes.shading_oklab_difference(color.Oklab, under) >= Alike)
                    .Map(static color => (color.Color, (double)color.Share))).ToOption().Map(palette => look with { Palette = palette }),
            _ => look,
        };
}

// --- [LISTING]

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

    public string Digest { get; init; } = "";

    // --- [READING]

    internal static ReadOnlyMemory<byte> Source { get; } = Embedded();

    public static MaterialListing Current { get; } = Read(Source.Span, Beside());

    private static readonly FrozenDictionary<string, TexelChannel> s_exchanged = Current.Channels.DistinctBy(static channel => channel.Exchange, StringComparer.Ordinal)
        .ToFrozenDictionary(static channel => channel.Exchange, StringComparer.Ordinal);

    private static byte[] Beside() {
        string file = Path.Combine(Path.GetDirectoryName(typeof(MaterialListing).Assembly.Location) ?? AppContext.BaseDirectory, "rasm-materials-looks.json");
        return File.Exists(file) ? File.ReadAllBytes(file) : [];
    }

    internal static Option<TexelChannel> Channel(string exchange) => s_exchanged.TryGetValue(exchange, out TexelChannel? channel) ? Some(channel) : None;

    public static MaterialListing Read(ReadOnlySpan<byte> source, ReadOnlySpan<byte> looks = default)
        => Decoded<MaterialListing>(source) with { Looks = looks.IsEmpty ? new() : Decoded<MaterialLooks>(looks) };

    private static T Decoded<T>(ReadOnlySpan<byte> source) => JsonSerializer.Deserialize<T>(source, s_json) ?? throw new JsonException(typeof(T).Name);

    private static byte[] Embedded() {
        using Stream listing = typeof(MaterialListing).Assembly.GetManifestResourceStream("materials.json") ?? throw new MissingManifestResourceException("materials.json");
        byte[] bytes = new byte[listing.Length];
        listing.ReadExactly(bytes);
        return bytes;
    }

    internal MaterialListing With(MaterialListing later)
        => this with {
            Records = Records.Map(record => later.Record(record.Name).Map(next => record with {
                Presets = toSeq((record.Presets + next.Presets).DistinctBy(static preset => preset.Name, StringComparer.Ordinal)),
            }).IfNone(record)) + later.Records.Filter(record => Record(record.Name).IsNone),
            Chains = Chains.SetItems(later.Chains),
            Deviations = Deviations.SetItems(later.Deviations),
        };

    public bool Equals([NotNullWhen(true)] MaterialListing? other) => ReferenceEquals(this, other);

    public override int GetHashCode() => RuntimeHelpers.GetHashCode(this);

    // --- [SCENES]

    public Seq<(string Path, string Title, string Help, Scale Scale)> Surroundings => Scales<material_light_sources>();

    public Seq<(string Path, string Title, string Help, Scale Scale)> Strands => Scales<material_strand_point>() + Scales<shading_surface_fiber>();

    public Seq<(string Path, string Title, string Help, Scale Scale)> Sampling => Scales<material_sampling>();

    private Seq<(string Path, string Title, string Help, Scale Scale)> Scales<T>() where T : unmanaged
        => Record(typeof(T).Name).ToSeq().Bind(Places).Filter(static place => !place.IsList && place.Parameter is MaterialParameter.Number or MaterialParameter.Color)
            .Map(static place => (place.Path, place.Title, place.Parameter.Meaning, MaterialEditor.Scaled(place.Parameter, place.Parameter is MaterialParameter.Valued { Whole: true }))).Strict();

    // --- [MATERIALS]

    public Seq<string> MeasuredSpreads { get; private init; }

    public Seq<ListedMaterial> Materials
        => toSeq((Stages(static role => role is MaterialRole.Substance or MaterialRole.Finish or MaterialRole.Wear, static (_, stage) => Formed(stage))
                + toSeq(Chains).Map(chain => Listed(chain.Value, chain.Key, chain.Value.Role, (None, chain.Value.Family), Formed(new JsonObject { ["chain"] = chain.Key }), Looks.Chains.GetValueOrDefault(chain.Key))))
            .OrderBy(static material => material.Role != Some(MaterialRole.Substance))).Strict();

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

    internal Seq<MaterialPreset> Presets<TRecord>() where TRecord : unmanaged => Record(typeof(TRecord).Name).Map(static record => record.Presets).IfNone([]);

    internal MaterialPreset Preset(string record, string name)
        => Record(record).Bind(held => held.Preset(name)).IfNone(() => new MaterialPreset { Name = name, Title = name, Origin = Some((this, record)) });

    // --- [PLACES]

    internal Option<MaterialRecord> Record(string name) => _records.TryGetValue(name, out MaterialRecord? found) ? Some(found) : None;

    internal Seq<MaterialPlace> Places(MaterialRecord record) => Places(record, None, static _ => true, static place => place.Parameter.Count.IfNone(0));

    internal Seq<MaterialPlace> Places(
        MaterialRecord record, Option<MaterialPlace> within, Func<MaterialPlace, bool> include, Func<MaterialPlace, int> entries) {
        return record.Members(within).Filter(include).Bind(place =>
            place.IsList ? place.Cons(toSeq(Range(0, entries(place))).Bind(at => Held(place.At(at)))) : Held(place));

        Seq<MaterialPlace> Held(MaterialPlace place) => place.Cons(Inside(place.Parameter).ToSeq().Bind(inner => Places(inner, place, include, entries)));
    }

    internal Option<MaterialPlace> Place(MaterialRecord record, int offset, int size, Option<MaterialPlace> within = default)
        => from parameter in record.Parameters.Filter(member => member.Offset <= offset).Last
           let inside = offset - parameter.Offset
           let at = parameter switch {
               { Count.IsSome: true, Stride: var stride } => size <= stride ? Some(inside / stride) : None,
               MaterialParameter.Valued { Lanes: > 1 } valued when size <= valued.Scalar.Size => inside / valued.Scalar.Size,
               MaterialParameter.Valued or MaterialParameter.Part or MaterialParameter.Rows or MaterialParameter.Picture or MaterialParameter.Guide or MaterialParameter.Response => Option<int>.None,
           }
           let left = inside - at.Filter(_ => parameter.Count.IsSome).IfNone(0) * parameter.Stride
           let member = new MaterialPlace(record, parameter, within, at)
           from place in Inside(parameter).Filter(inner => parameter is MaterialParameter.Part && (left > 0 || size < inner.Size))
               .Match(Some: inner => Place(inner, left, size, member), None: () => Some(member))
           select place;

    internal Option<MaterialPlace> Place(MaterialRecord record, string path)
        => toSeq(path.Split('.')).FoldM((Within: Option<MaterialPlace>.None, Record: Some(record)), (held, step) => Stepped(held, step)).As().Bind(static held => held.Within);

    private Option<(Option<MaterialPlace> Within, Option<MaterialRecord> Record)> Stepped((Option<MaterialPlace> Within, Option<MaterialRecord> Record) held, string step)
        => from around in held.Record
           from named in step.IndexOf('[', StringComparison.Ordinal) switch {
               < 0 => Some((Name: step, At: Option<int>.None)),
               var bracket when step.EndsWith(']') => parseInt(step[(bracket + 1)..^1]).Map(at => (Name: step[..bracket], At: Some(at))),
               _ => None,
           }
           from parameter in around.Parameters.Find(member => string.Equals(member.Name, named.Name, StringComparison.Ordinal))
           where named.At.ForAll(at => at >= 0 && (parameter is MaterialParameter.Rows || at < parameter.Count.IfNone(parameter is MaterialParameter.Valued ? parameter.Lanes : 0)))
           select (Within: Some(new MaterialPlace(around, parameter, held.Within, named.At)), Record: Inside(parameter));

    internal Option<MaterialRecord> Inside(MaterialParameter parameter)
        => parameter switch {
            MaterialParameter.Part part => Record(part.Record),
            MaterialParameter.Rows rows => Record(rows.Record),
            MaterialParameter.Valued or MaterialParameter.Picture or MaterialParameter.Guide or MaterialParameter.Response => None,
        };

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
