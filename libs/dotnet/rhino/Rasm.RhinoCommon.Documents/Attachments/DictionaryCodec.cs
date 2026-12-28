using System.Drawing;
using System.Globalization;
using System.Reflection;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Storage.Documents;
using Rasm.Storage.Serialization;
using Rhino;
using Rhino.Collections;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Runtime;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Documents.Attachments;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DictionaryCodec<T>(string Name, int Version, Func<T, Fin<ArchivableDictionary>> Encode, Func<ArchivableDictionary, Fin<T>> Decode) {
    private const string Placement = nameof(Placement);

    public Option<Func<T, Transform, Fin<T>>> Transformed { get; init; }

    // --- [DICTIONARIES]

    public Fin<ArchivableDictionary> ToDictionary(T value)
        => Encode(value).Bind(encoded => Fault.Unless(!encoded.ContainsKey(Placement), RhinoReason.Taken, (Name, Placement))
            .Map(_ => ignore((encoded.Name, encoded.Version) = (Name, Version)).Return(encoded)));

    public Fin<Envelope<T, ArchivableDictionary>> FromDictionary(ArchivableDictionary stored) => Document.Decode(stored, Decode, stored.Version, maximum: Version, minimum: Version);

    public Error Refusal(ArchivableDictionary stored) => Fault.Of(RhinoReason.Unreadable, (Name, Stored: stored.Version, Current: Version));

    internal Fin<Option<T>> Read(ArchivableDictionary source, Transform placement)
        => source.Find<ArchivableDictionary>(Name).Bind(found => found.Match<Fin<Option<T>>>(
            Some: stored => FromDictionary(stored).Bind<Option<T>>(record => record switch {
                Envelope<T, ArchivableDictionary>.Decoded { Value: var value } =>
                    stored.Find<Transform>(Placement).Bind(saved => Followed(value, saved.IfNone(Transform.Identity), placement)).Map(Some),
                Envelope<T, ArchivableDictionary>.Absent => Option<T>.None,
                Envelope<T, ArchivableDictionary>.Newer { Raw: var raw } => Refusal(raw),
            }),
            None: static () => Option<T>.None));

    internal Fin<Unit> Write(ArchivableDictionary target, Option<T> value, Transform placement)
        => from held in target.Find<ArchivableDictionary>(Name)
           from writable in held.Filter(stored => stored.Version > Version).Match<Fin<Unit>>(Some: stored => Refusal(stored), None: static () => unit)
           from written in value.Match(
               Some: state => from record in ToDictionary(state)
                              from placed in Fault.Unless(placement == Transform.Identity || record.Set(Placement, placement), RhinoReason.Declined, Name)
                              from stored in target.Put(Name, record)
                              select unit,
               None: () => target.Erase(Name))
           select written;

    private Fin<T> Followed(T value, Transform saved, Transform current)
        => Transformed.Filter(_ => saved != current).Match<Fin<T>>(
            Some: follow => Fault.Unless(saved.TryGetInverse(out Transform back), RhinoReason.Unsupported, (Name, saved)).Bind(_ => follow(value, current * back)),
            None: () => value);

    // --- [OWNERS]

    public Fin<Option<T>> Read(CommonObject owner)
        => (owner is RhinoObject placed ? placed.Attributes : owner).SharedDictionary.Match(
            Some: shared => Read(shared.Dictionary, shared.Transform),
            None: static () => Option<T>.None);

    public Step<TOwner> Save<TOwner>(T value) where TOwner : CommonObject
        => Step.Write<TOwner>(owner => IO.lift(() => Write(owner, Some(value)))) with {
            Holds = Some<Func<TOwner, bool>>(owner => Read(owner).Exists(held => held == Some(value))),
        };

    public Step<TOwner> Edit<TOwner>(Func<Option<T>, Fin<Option<T>>> change) where TOwner : CommonObject
        => Step.Write<TOwner>(owner => IO.lift(() => Read(owner).Bind(change).Bind(next => Write(owner, next)))) with {
            Holds = Some<Func<TOwner, bool>>(owner => Read(owner).Exists(held => change(held).Exists(next => next == held))),
        };

    private Fin<Unit> Write(CommonObject owner, Option<T> value)
        => owner is RhinoObject
            ? Fault.Of(RhinoReason.Unwritable, (Name, owner.GetType()))
            : (value.IsSome && owner.UserDictionary is null ? None : owner.SharedDictionary).Match(
                Some: shared => Write(shared.Dictionary, value, shared.Transform),
                None: () => Fault.Unless(value.IsNone, RhinoReason.Unwritable, (Name, owner.GetType())));

    // --- [DOCUMENTS]

    public IO<Seq<Guid>> Save(RhinoDoc doc, ObjectTarget target, T value, Option<ObjectModes> modes = default)
        => ObjectEdits.Attributes(doc, target, _ => [Save<ObjectAttributes>(value)], modes);

    public IO<Seq<Guid>> Edit(RhinoDoc doc, ObjectTarget target, Func<Option<T>, Fin<Option<T>>> change, Option<ObjectModes> modes = default)
        => ObjectEdits.Attributes(doc, target, _ => [Edit<ObjectAttributes>(change)], modes);

    public IO<Seq<(Seq<Guid> Path, Fin<T> Value)>> Read(RhinoDoc doc, ObjectTarget target, bool nested = false)
        => target.In(doc).Map(found => found.Bind(new Records(this, nested).Of).Strict()).OnMainThread;

    private sealed class Records {
        private readonly DictionaryCodec<T> _codec;
        private readonly bool _nested;
        private readonly Func<InstanceDefinition, Seq<(Seq<Guid> Path, Fin<T> Value)>> _members;

        internal Records(DictionaryCodec<T> codec, bool nested)
            => (_codec, _nested, _members) = (codec, nested, memoUnsafe((InstanceDefinition definition) => Conversions.Rows(definition.GetObjects()).Bind(Of).Strict()));

        internal Seq<(Seq<Guid> Path, Fin<T> Value)> Of(RhinoObject held) {
            Seq<(Seq<Guid> Path, Fin<T> Value)> own = _codec.Read(held).Match(
                Succ: found => found.ToSeq().Map(value => (Path: Seq(held.Id), Value: Fin.Succ(value))),
                Fail: error => Seq((Path: Seq(held.Id), Value: Fin.Fail<T>(error))));
            return _nested && held is InstanceObject { InstanceDefinition: { } definition } instance
                ? own + _members(definition).Map(row => (
                    Path: held.Id.Cons(row.Path), Value: row.Value.Bind(value => _codec.Followed(value, Transform.Identity, instance.InstanceXform))))
                : own;
        }
    }

    // --- [ARCHIVES]

    public IO<Unit> Write(BinaryArchiveWriter writer, uint typeCode, T value)
        => IO.lift(() => ToDictionary(value)).Bind(dictionary => AttachedData.Write(writer, typeCode, dictionary));

    public IO<Envelope<T, ArchivableDictionary>> Read(BinaryArchiveReader reader, uint typeCode)
        => (from chunk in use(
                IO.lift(() => Fault.Unless(reader.BeginRead3dmChunk(typeCode, out _, out _), RhinoReason.Declined, typeCode)),
                _ => Calls.Accepted(() => reader.EndRead3dmChunk(suppressPartiallyReadChunkWarning: true)))
            from dictionary in IO.lift(() => {
                ArchivableDictionary? stored = reader.ReadDictionary();
                return Fault.Unless(!reader.ReadErrorOccured, RhinoReason.Unreadable, typeCode).Bind(_ => Conversions.Required(stored, subject: typeCode));
            })
            from record in IO.lift(() => FromDictionary(dictionary))
            select record).Bracket();
}

public sealed record DictionaryOwner(IO<ArchivableDictionary> Read, Func<Func<ArchivableDictionary, Fin<Unit>>, IO<Unit>> Edit) {
    public static DictionaryOwner Of<TOwner>(IO<TOwner> acquire, Option<Func<TOwner, IO<Unit>>> commit = default) where TOwner : CommonObject
        => new(
            acquire.Map(static owner => owner.AttachedDictionary),
            edit => acquire.Bind(owner => IO.lift(() => Optional(owner.UserDictionary).ToFin(Fault.Of(RhinoReason.Unwritable, owner)).Bind(edit))
                >> commit.Map(write => write(owner)).IfNone(unitIO)));

    public IO<Option<T>> Load<T>(DictionaryCodec<T> codec) => Read.Bind(source => IO.lift(() => codec.Read(source, Transform.Identity)));

    public IO<Unit> Save<T>(DictionaryCodec<T> codec, T value) => Edit(target => codec.Write(target, Some(value), Transform.Identity));

    public IO<Unit> Remove<T>(DictionaryCodec<T> codec) => Edit(target => codec.Write(target, None, Transform.Identity));
}

file sealed record Coordinate(UnitsNet.Angle Latitude, UnitsNet.Angle Longitude);

file sealed record CustomUnit(string? Name = null, double MetersPerUnit = 0d);

file sealed class ColorJson : JsonConverter<Color> {
    private static readonly ColorConverter s_names = new();

    public override Color Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        string? text = reader.TokenType is JsonTokenType.String ? reader.GetString() : null;
        return Try.lift(() => s_names.ConvertFromInvariantString(text ?? throw new JsonException($"Expected {nameof(Color)} string"))
                is Color { IsEmpty: false } named ? Color.FromArgb(named.ToArgb()) : Color.Empty).Run()
            .IfFail(error => throw new JsonException($"Invalid {nameof(Color)} value '{text}'", error.ToException()));
    }

    public override void Write(Utf8JsonWriter writer, Color value, JsonSerializerOptions options)
        => writer.WriteStringValue(value.IsEmpty ? "" : string.Create(CultureInfo.InvariantCulture, $"#{value.ToArgb():X8}"));
}

file sealed class UnicolourJson : JsonConverter<Unicolour> {
    public override Unicolour Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => JsonSerializer.Deserialize<double[]>(ref reader, options) is [var red, var green, var blue, var alpha]
            ? new Unicolour(ColourSpace.RgbLinear, red, green, blue, alpha)
            : throw new JsonException($"{nameof(Unicolour)} holds no linear red, green, blue and alpha");

    public override void Write(Utf8JsonWriter writer, Unicolour value, JsonSerializerOptions options)
        => JsonSerializer.Serialize(writer, (double[])[value.RgbLinear.R, value.RgbLinear.G, value.RgbLinear.B, value.Alpha.A], options);
}

file sealed class GeoCoordinateJson : JsonConverter<GeoCoordinate> {
    public override GeoCoordinate Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => JsonSerializer.Deserialize<Coordinate>(ref reader, options) is { } held
            ? GeoCoordinate.Validated(held.Latitude, held.Longitude).IfFail(static error => throw new JsonException(error.Message))
            : throw new JsonException($"{nameof(GeoCoordinate)} holds no latitude and longitude");

    public override void Write(Utf8JsonWriter writer, GeoCoordinate value, JsonSerializerOptions options)
        => JsonSerializer.Serialize(writer, new Coordinate(value.Latitude, value.Longitude), options);
}

file sealed class LengthUnitJson : JsonConverter<LengthUnit> {
    public override LengthUnit Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => reader.TokenType is JsonTokenType.StartObject
            ? JsonSerializer.Deserialize<CustomUnit>(ref reader, options) switch {
                { Name: { } name, MetersPerUnit: var scale } => Try.lift(() => LengthUnit.FromCustomUnitSystem(name, scale)).Run()
                    .IfFail(static error => throw new JsonException("Invalid custom length unit", error.ToException())),
                _ => default,
            }
            : JsonSerializer.Deserialize<UnitSystem>(ref reader, options) switch {
                UnitSystem.None => default,
                UnitSystem.Unset => LengthUnit.Unset,
                var system => LengthUnit.IsKnownLengthUnit(system, out LengthUnit unit) ? unit : throw new JsonException($"{system} has no length unit"),
            };

    public override void Write(Utf8JsonWriter writer, LengthUnit value, JsonSerializerOptions options) {
        UnitSystem system = value.ToUnitSystem(out double metersPerUnit);
        JsonSerializer.Serialize<object>(writer, system is UnitSystem.CustomUnits ? new CustomUnit(value.Name, metersPerUnit) : system, options);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DictionaryCodec {

    // --- [CODECS]

    public static DictionaryCodec<T> Of<T>(string name, int version, StoreCodec<T> codec)
        => new(
            name, version,
            value => from encoded in codec.Encode(value)
                     let target = new ArchivableDictionary()
                     from stored in Fault.Unless(target.Set(Entry(encoded.Kind), encoded.Bytes.ToArray()), RhinoReason.Declined, encoded.Kind)
                     select target,
            stored => stored.Required<byte[]>(Entry(codec.Kind)).Bind(bytes => codec.Decode(new EncodedBytes(codec.Kind, bytes))));

    public static DictionaryCodec<T> Json<T>(string name, int version) => Of<T>(name, version, Info<T>());

    private static string Entry(CodecKind kind) => kind.Map(json: nameof(CodecKind.Json), msgPack: nameof(CodecKind.MsgPack), cbor: nameof(CodecKind.Cbor));

    // --- [JSON]

    public static JsonSerializerOptions Options { get; } = new(StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver { Modifiers = { Cased } })) {
        Converters = { new ColorJson(), new UnicolourJson(), new LengthUnitJson(), new GeoCoordinateJson() },
    };

    public static JsonTypeInfo<T> Info<T>() => (JsonTypeInfo<T>)Options.GetTypeInfo(typeof(T));

    private static void Cased(JsonTypeInfo info) {
        Seq<Type> cases = info is { Kind: JsonTypeInfoKind.Object, Type: { IsAbstract: true, IsValueType: false }, PolymorphismOptions: null }
            ? toSeq(info.Type.GetNestedTypes(BindingFlags.Public | BindingFlags.NonPublic))
                .Filter(nested => nested is { IsClass: true, IsSealed: true } && nested.GetGenericArguments().Length == info.Type.GenericTypeArguments.Length)
                .Map(nested => nested.IsGenericTypeDefinition ? nested.MakeGenericType(info.Type.GenericTypeArguments) : nested)
                .Filter(nested => nested.IsAssignableTo(info.Type))
                .Strict()
            : [];
        _ = cases.Iter(nested => (info.PolymorphismOptions ??= new JsonPolymorphismOptions()).DerivedTypes.Add(new JsonDerivedType(nested, nested.Name)));
    }

    public static Fin<T> Decoded<T>(string name, Func<T?> read)
        => Try.lift(read).Run()
            .MapFail(error => error.HasException<JsonException>() || error.HasException<NotSupportedException>() ? Fault.Of(RhinoReason.Unreadable, name, inner: error) : error)
            .Bind(value => value is { } held ? Fin.Succ(held) : Fault.Of(RhinoReason.Missing, name));
}
