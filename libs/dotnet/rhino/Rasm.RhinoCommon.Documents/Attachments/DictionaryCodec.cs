using System.Collections.Generic;
using System.ComponentModel;
using System.Drawing;
using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Storage.Documents;
using Rasm.Storage.Serialization;
using Rhino;
using Rhino.Collections;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Attachments;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DictionaryCodec<T>(string Name, int Version, Func<T, Fin<ArchivableDictionary>> Encode, Func<ArchivableDictionary, Fin<T>> Decode) {
    private const string Placement = nameof(Placement);

    public Option<Func<T, Transform, Fin<T>>> Transformed { get; init; }

    public Seq<Func<ArchivableDictionary, Fin<ArchivableDictionary>>> Upgrades { get; init; }

    // --- [DICTIONARIES]

    public Fin<ArchivableDictionary> ToDictionary(T value)
        => Encode(value).Bind(encoded => Fault.Unless(!encoded.ContainsKey(Placement), RhinoReason.Taken, (Name, Placement))
            .Map(_ => ignore((encoded.Name, encoded.Version) = (Name, Version)).Return(encoded)));

    public Fin<Envelope<T, ArchivableDictionary>> FromDictionary(ArchivableDictionary stored)
        => Document.Decode(
            stored,
            held => Upgrades.Skip(Upgrades.Count + held.Version - Version).FoldM(held, static (current, upgrade) => upgrade(current)).As().Bind(Decode),
            stored.Version, maximum: Version, minimum: Version - Upgrades.Count);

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

    public IO<Seq<(Seq<Guid> Path, Fin<T> Value)>> Read(RhinoDoc doc, ObjectTarget target, bool nested = false) {
        Func<RhinoObject, Fin<Option<T>>> read = memoUnsafe((RhinoObject held) => Read(held));
        return target.In(doc)
            .Bind(found => Instances.Placed(found, _ => nested ? BlockEntry.Keep | BlockEntry.Open : BlockEntry.Keep))
            .Map(pieces => pieces.Choose(piece => read(piece.Object).Match(
                Succ: held => held.Map(value => (piece.Path, Value: Followed(value, Transform.Identity, piece.Placement))),
                Fail: error => Some((piece.Path, Value: Fin.Fail<T>(error))))).Strict())
            .OnMainThread;
    }

    // --- [ARCHIVES]

    public IO<Unit> Write(BinaryArchiveWriter writer, uint typeCode, T value)
        => IO.lift(() => ToDictionary(value)).Bind(dictionary => AttachedData.Write(writer, typeCode, dictionary));

    public IO<Envelope<T, ArchivableDictionary>> Read(BinaryArchiveReader reader, uint typeCode)
        => (from chunk in use(
                IO.lift(() => Fault.Unless(reader.BeginRead3dmChunk(typeCode, out _, out _), RhinoReason.Declined, typeCode)),
                _ => Calls.Accepted(() => reader.EndRead3dmChunk(suppressPartiallyReadChunkWarning: true)))
            from dictionary in IO.lift(() => AttachedData.Dictionary(reader, typeCode))
            from record in IO.lift(() => FromDictionary(dictionary))
            select record).Bracket();
}

public sealed record DictionaryOwner(IO<ArchivableDictionary> Read, Func<Func<ArchivableDictionary, Fin<Unit>>, IO<Unit>> Edit) {
    public Option<HostEvent<Unit>> Changed { get; init; }

    public IO<Option<T>> Load<T>(DictionaryCodec<T> codec) => Read.Bind(source => IO.lift(() => codec.Read(source, Transform.Identity)));

    public IO<Unit> Save<T>(DictionaryCodec<T> codec, T value) => Edit(target => codec.Write(target, Some(value), Transform.Identity));

    public IO<Unit> Remove<T>(DictionaryCodec<T> codec) => Edit(target => codec.Write(target, None, Transform.Identity));
}

[Description("A value laid on an object in axes of its own, which move, turn and scale with the object")]
public sealed record Placed<T>(Point3d Origin, Vector3d X, Vector3d Y, Vector3d Z, T Value) {
    [Description("From the axes of the value to the model")]
    public Transform ToModel => Transform.ChangeBasis(Origin, X, Y, Z, Point3d.Origin, Vector3d.XAxis, Vector3d.YAxis, Vector3d.ZAxis);

    internal Placed<T> Moved(Transform motion) => this with { Origin = motion * Origin, X = motion * X, Y = motion * Y, Z = motion * Z };
}

file sealed record Coordinate(UnitsNet.Angle Latitude, UnitsNet.Angle Longitude);

file sealed record CustomUnit(string Name, double MetersPerUnit);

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
            ? JsonSerializer.Deserialize<CustomUnit>(ref reader, options) is { } custom
                ? Try.lift(() => LengthUnit.FromCustomUnitSystem(custom.Name, custom.MetersPerUnit)).Run()
                    .IfFail(static error => throw new JsonException("Invalid custom length unit", error.ToException()))
                : throw new JsonException($"{nameof(LengthUnit)} holds no name and scale")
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

    public static DictionaryCodec<T> Json<T>(string name, int version, params Seq<Func<JsonNode, Fin<JsonNode>>> upgrades)
        => Of<T>(name, version, Info<T>()) with { Upgrades = upgrades.Map(step => fun((ArchivableDictionary stored) => Upgraded(name, stored, step))).Strict() };

    public static DictionaryCodec<Seq<Placed<T>>> Placed<T>(string name, int version, params Seq<Func<JsonNode, Fin<JsonNode>>> upgrades)
        => Json<Seq<Placed<T>>>(name, version, upgrades) with {
            Transformed = Some<Func<Seq<Placed<T>>, Transform, Fin<Seq<Placed<T>>>>>(static (values, motion) => values.Map(value => value.Moved(motion)).Strict()),
        };

    private static Fin<ArchivableDictionary> Upgraded(string name, ArchivableDictionary stored, Func<JsonNode, Fin<JsonNode>> step)
        => from bytes in stored.Required<byte[]>(Entry(CodecKind.Json))
           from node in Decoded(name, () => JsonNode.Parse(bytes))
           from next in step(node)
           let target = new ArchivableDictionary()
           from written in target.Put(Entry(CodecKind.Json), JsonSerializer.SerializeToUtf8Bytes(next, Options))
           select target;

    private static string Entry(CodecKind kind) => kind.Map(json: nameof(CodecKind.Json), msgPack: nameof(CodecKind.MsgPack), cbor: nameof(CodecKind.Cbor));

    // --- [JSON]

    public static JsonSerializerOptions Options { get; } = new JsonSerializerOptions(StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver())) {
        Converters = { new ColorJson(), new UnicolourJson(), new LengthUnitJson(), new GeoCoordinateJson() },
    }.WithCases();

    public static JsonTypeInfo<T> Info<T>() => (JsonTypeInfo<T>)Options.GetTypeInfo(typeof(T));

    public static Fin<T> Decoded<T>(string name, Func<T?> read)
        => Try.lift(read).Run()
            .MapFail(error => error.HasException<JsonException>() || error.HasException<NotSupportedException>() ? Fault.Of(RhinoReason.Unreadable, name, inner: error) : error)
            .Bind(value => value is { } held ? Fin.Succ(held) : Fault.Of(RhinoReason.Missing, name));
}

public static class ArchivableDictionaries {
    private static readonly Guid s_shared = new(0x2544A64E, 0x220D, 0x4D65, 0xB8, 0xD4, 0x61, 0x1B, 0xB5, 0x7B, 0x46, 0xC7);

    extension(CommonObject owner) {
        internal Option<UserDictionary> SharedDictionary
            => owner.HasUserData ? toSeq(owner.UserData.OfType<UserDictionary>()).Find(static data => data.GetType().GUID == s_shared) : None;

        public ArchivableDictionary AttachedDictionary
            => owner.SharedDictionary.Map(static shared => shared.Dictionary).IfNone(static () => new ArchivableDictionary());
    }

    extension(ArchivableDictionary dictionary) {
        public Fin<Option<T>> Find<T>(string key) where T : notnull
            => (dictionary.TryGetValue(key, out object held), held, typeof(T).IsEnum) switch {
                (false, _, _) => Option<T>.None,
                (true, string text, true) => Enum.TryParse(typeof(T), text, ignoreCase: true, out object? parsed)
                    && (Enum.IsDefined(typeof(T), parsed) || typeof(T).IsDefined(typeof(FlagsAttribute), inherit: false))
                    ? Conversions.Cast<T>(parsed, key).Map(Some)
                    : Fault.Of(RhinoReason.Mismatched, (key, text, typeof(T))),
                (true, byte or sbyte or short or ushort or int or uint or long or ulong, true) =>
                    Try.lift(() => Convert.ChangeType(held, Enum.GetUnderlyingType(typeof(T)), CultureInfo.InvariantCulture))
                        .Run()
                        .MapFail(error => Fault.Of(RhinoReason.Mismatched, (key, held, typeof(T)), inner: error))
                        .Bind(converted => Enum.IsDefined(typeof(T), converted) || typeof(T).IsDefined(typeof(FlagsAttribute), inherit: false)
                            ? Conversions.Cast<T>(Enum.ToObject(typeof(T), converted), key).Map(Some)
                            : Fault.Of(RhinoReason.Mismatched, (key, held, typeof(T)))),
                (true, _, _) => Conversions.Cast<T>(held, key).Map(Some),
            };

        public Fin<T> Required<T>(string key) where T : notnull => dictionary.Find<T>(key).Bind(found => found.ToFin(Fault.Of(RhinoReason.Missing, key)));

        public Fin<Unit> Put<T>(string key, T value) where T : notnull {
            Fin<bool> accepted = value switch {
                bool held => dictionary.Set(key, held),
                byte held => dictionary.Set(key, held),
                sbyte held => dictionary.Set(key, held),
                short held => dictionary.Set(key, held),
                ushort held => dictionary.Set(key, held),
                int held => dictionary.Set(key, held),
                uint held => dictionary.Set(key, held),
                long held => dictionary.Set(key, held),
                float held => dictionary.Set(key, held),
                double held => dictionary.Set(key, held),
                Guid held => dictionary.Set(key, held),
                string held => dictionary.Set(key, held),
                Color held => dictionary.Set(key, held),
                System.Drawing.Point held => dictionary.Set(key, held),
                PointF held => dictionary.Set(key, held),
                Rectangle held => dictionary.Set(key, held),
                RectangleF held => dictionary.Set(key, held),
                Size held => dictionary.Set(key, held),
                SizeF held => dictionary.Set(key, held),
                System.Drawing.Font held => dictionary.Set(key, held),
                Rhino.Geometry.Interval held => dictionary.Set(key, held),
                Point2d held => dictionary.Set(key, held),
                Point3d held => dictionary.Set(key, held),
                Point4d held => dictionary.Set(key, held),
                Vector2d held => dictionary.Set(key, held),
                Vector3d held => dictionary.Set(key, held),
                BoundingBox held => dictionary.Set(key, held),
                Ray3d held => dictionary.Set(key, held),
                Transform held => dictionary.Set(key, held),
                Plane held => dictionary.Set(key, held),
                Line held => dictionary.Set(key, held),
                Point3f held => dictionary.Set(key, held),
                Vector3f held => dictionary.Set(key, held),
                ArchivableDictionary held => dictionary.Set(key, held),
                MeshingParameters held => dictionary.Set(key, held),
                GeometryBase held => dictionary.Set(key, held),
                ObjRef held => dictionary.Set(key, held),
                IEnumerable<bool> held => dictionary.Set(key, held),
                IEnumerable<byte> held => dictionary.Set(key, held),
                IEnumerable<sbyte> held => dictionary.Set(key, held),
                IEnumerable<short> held => dictionary.Set(key, held),
                IEnumerable<int> held => dictionary.Set(key, held),
                IEnumerable<float> held => dictionary.Set(key, held),
                IEnumerable<double> held => dictionary.Set(key, held),
                IEnumerable<Guid> held => dictionary.Set(key, held),
                IEnumerable<string> held => dictionary.Set(key, held),
                IEnumerable<ObjRef> held => dictionary.Set(key, held),
                IEnumerable<GeometryBase> held => dictionary.Set(key, held),
                Enum held => dictionary.Set(key, held.ToString()),
                _ => Fault.Of(RhinoReason.Mismatched, (key, typeof(T))),
            };
            return accepted.Bind(set => Fault.Unless(set, RhinoReason.Declined, key));
        }

        public Fin<Unit> Erase(string key)
            => Fault.Unless(!dictionary.ContainsKey(key) || (dictionary.Set(key, val: false) && dictionary.Remove(key)), RhinoReason.Unwritable, key);
    }
}
