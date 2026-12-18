using System.Collections.Generic;
using System.ComponentModel;
using System.Drawing;
using System.Reflection;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using NodaTime;
using Rasm.Data;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Collections;
using Rhino.DocObjects;
using Rhino.Runtime;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Documents.Attachments;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DictionaryCodec<T>(string Name, int Version, Func<T, Fin<ArchivableDictionary>> Encode, Func<ArchivableDictionary, Fin<T>> Decode) {
    public Fin<ArchivableDictionary> ToDictionary(T value) => Encode(value).Map(encoded => ignore((encoded.Name, encoded.Version) = (Name, Version)).Return(encoded));

    internal Fin<Option<ArchivableDictionary>> ToDictionary(Envelope<T, ArchivableDictionary> record)
        => record switch {
            Envelope<T, ArchivableDictionary>.Decoded { Value: var value } => ToDictionary(value).Map(Some),
            Envelope<T, ArchivableDictionary>.Absent => Option<ArchivableDictionary>.None,
            Envelope<T, ArchivableDictionary>.Newer { Raw: var raw } => Some(raw),
        };

    public Fin<Envelope<T, ArchivableDictionary>> FromDictionary(ArchivableDictionary stored) => Document.Decode(stored, Decode, stored.Version, maximum: Version, minimum: Version);

    internal Fin<Unit> Writable(ArchivableDictionary target)
        => target.Find<ArchivableDictionary>(Name).Bind(held => held.Filter(stored => stored.Version > Version)
            .Match(Some: stored => Fin.Fail<Unit>(Refusal(stored)), None: static () => unit));

    public Error Refusal(ArchivableDictionary stored) => Fault.Of(RhinoReason.Unreadable, (Name, Stored: stored.Version, Current: Version));
}

public sealed record DictionaryOwner(IO<ArchivableDictionary> Read, Func<Func<ArchivableDictionary, Fin<Unit>>, IO<Unit>> Edit) {
    public static DictionaryOwner Of<TOwner>(IO<TOwner> acquire, Option<Func<TOwner, IO<Unit>>> commit = default) where TOwner : CommonObject
        => new(
            acquire.Map(static owner => owner.AttachedDictionary),
            edit =>
                from owner in acquire
                from edited in IO.lift(() => Optional(owner.UserDictionary).ToFin(Fault.Of(RhinoReason.Unwritable, owner)).Bind(edit))
                from committed in commit.Traverse(write => write(owner)).As()
                select edited);

    public IO<Option<T>> Load<T>(DictionaryCodec<T> codec)
        => Read.Bind(source => IO.lift(() => source.Find<ArchivableDictionary>(codec.Name)
            .Bind(stored => stored.Traverse(codec.FromDictionary).As())
            .Map(static record => record.Bind(static held => held.Present))));

    public IO<Unit> Save<T>(DictionaryCodec<T> codec, T value)
        => Edit(target => codec.Writable(target)
            .Bind(_ => codec.ToDictionary(value))
            .Bind(record => target.Put(codec.Name, record)));

    public IO<Unit> Remove<T>(DictionaryCodec<T> codec) => Edit(target => codec.Writable(target).Map(_ => ignore(target.Remove(codec.Name))));

    public IO<Unit> Replace(ArchivableDictionary source) => Edit(target => Fault.Unless(target.ReplaceContentsWith(source.Clone()), RhinoReason.Declined, source.Name));
}

public closed record AttachmentAddress : StoreAddress {
    public sealed record Entries(CommonObject Owner, string Name) : AttachmentAddress;

    public sealed record Attached(CommonObject Owner, string Slot, Func<AttachedDocuments> Create) : AttachmentAddress;

    public sealed record UserText(TextOwner Owner, Option<KeyName> Section = default) : AttachmentAddress;

    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => this switch {
            Entries entries => IO.lift<StoreInterpreter>(() => new DictionaryInterpreter(now, entries.Owner, entries.Name)),
            Attached attached => Scopes.Transfer(attached.Create, data => IO.lift(Conversions.Identified(data.GetType()))
                .Map(StoreInterpreter (_) => new DictionaryInterpreter(now, attached.Owner, attached.Slot, Some(data)))),
            UserText text => IO.lift<StoreInterpreter>(() => new UserTextInterpreter(now, text.Owner, text.Section)),
        };
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class DictionaryInterpreter(IO<Instant> now, CommonObject owner, string name, Option<AttachedDocuments> attachment = default) : StoreInterpreter(now) {
    private const string SchemaKey = "Schema";
    private const string AtKey = "At";

    // --- [OWNERSHIP]

    private readonly Atom<bool> _transferred = Atom(value: false);

    protected override StoreCapabilities Capabilities => StoreCapabilities.Documents | StoreCapabilities.DeleteDocument;

    public override ValueTask DisposeAsync() {
        _ = attachment.Filter(_ => !_transferred.Value).Iter(static data => data.Dispose());
        return base.DisposeAsync();
    }

    private Fin<ArchivableDictionary> Writable
        => attachment.Match(
            Some: data => owner.UserData.Find(data.GetType()) switch {
                AttachedDocuments held => held.Documents,
                null when !_transferred.Value && owner.UserData.Add(data) => ignore(_transferred.Swap(static _ => true)).Return(data.Documents),
                _ => Fault.Of(DataReason.AccessDenied, (Owner: owner.GetType(), Slot: name)),
            },
            None: () => Optional(owner.UserDictionary).ToFin(Fault.Of(DataReason.AccessDenied, (Owner: owner.GetType(), Slot: name))));

    // --- [DOCUMENTS]

    protected override Fin<IO<IO<Option<Stored<EncodedBytes>>>>> GetDocument(string collection, string key)
        => IO.lift(() => Bucket(collection).Bind(bucket => bucket.Nested(key))
                .Bind(found => found.Traverse(entry => Entry(key, entry)).As()))
            .OnMainThread.Map(static found => IO.pure(found));

    protected override Fin<IO<IO<Revision>>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when)
        => from supported in Fault.Unless(when.IsNone, DataReason.Unsupported, (name, collection, key, when))
           from valid in Fault.Unless(name.Length > 0 && collection.Length > 0 && key.Length > 0, DataReason.Invalid, (name, collection, key))
           select Now.Bind(at => IO.lift(() =>
               from entry in content.Dictionary
               from stamped in Fault.Unless(entry.Set(AtKey, at.ToUnixTimeTicks()) && version.ForAll(schema => entry.Set(SchemaKey, schema)),
                   DataReason.AccessDenied, (name, collection, key))
               from root in Writable
               from slot in root.Child(name)
               from bucket in slot.Child(collection)
               from stored in Fault.Unless(bucket.Set(key, entry), DataReason.AccessDenied, (name, collection, key))
               select content.Digest)).OnMainThread.Map(static revision => IO.pure(revision));

    protected override Fin<IO<IO<bool>>> DeleteDocument(string collection, string key, Option<Precondition> when)
        => Fault.Unless(when.IsNone, DataReason.Unsupported, (name, collection, key, when))
            .Map(_ => IO.lift(() => Bucket(collection).Map(bucket => bucket.Exists(held => held.Remove(key))))
                .OnMainThread.Map(static removed => IO.pure(removed)));

    protected override Fin<IO<IO<Seq<Stored<Unit>>>>> ListDocuments(string collection, Page page)
        => IO.lift(() => Bucket(collection).Bind(bucket => bucket.Traverse(held => Listed(held, page)).As()).Map(static rows => rows.IfNone([])))
            .OnMainThread.Map(static rows => IO.pure(rows));

    // --- [ENTRIES]

    private Fin<Option<ArchivableDictionary>> Bucket(string collection)
        => attachment.Match(
                Some: data => Optional(owner.UserData.Find(data.GetType()) as AttachedDocuments).Map(static held => held.Documents),
                None: () => Some(owner.AttachedDictionary))
            .Nested(name)
            .Bind(slot => slot.Nested(collection));

    private static Fin<Seq<Stored<Unit>>> Listed(ArchivableDictionary held, Page page)
        => page.Over(held.Keys, identity)
            .Traverse(key => held.Required<ArchivableDictionary>(key).Bind(entry => Entry(key, entry)).Map(static stored => stored.Metadata))
            .As();

    private static Fin<Stored<EncodedBytes>> Entry(string key, ArchivableDictionary entry)
        => from content in entry.Encoded
           from ticks in entry.Required<long>(AtKey)
           from at in Try.lift(() => Instant.FromUnixTimeTicks(ticks)).Run().MapFail(error => Fault.Of(DataReason.Unreadable, (key, ticks), inner: error))
           from schema in entry.Find<int>(SchemaKey)
           select content.Stored(key, at, schema);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DictionaryCodec {
    public static JsonSerializerOptions Options { get; } = new(StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver { Modifiers = { Cased } })) {
        Converters = { new TypeConverterJson<Color>(), new UnicolourJson(), new LengthUnitJson() },
    };

    public static JsonTypeInfo<T> Info<T>() => (JsonTypeInfo<T>)Options.GetTypeInfo(typeof(T));

    public static DictionaryCodec<T> Of<T>(string name, int version, StoreCodec<T> codec)
        => new(
            name, version,
            value => codec.Encode(value).Bind(static encoded => encoded.Dictionary),
            stored => stored.Encoded.Bind(codec.Decode));

    public static DictionaryCodec<T> Json<T>(string name, int version) => Of<T>(name, version, Info<T>());

    private static void Cased(JsonTypeInfo info) {
        Seq<Type> cases = info is { Kind: JsonTypeInfoKind.Object, Type.IsAbstract: true, PolymorphismOptions: null }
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

public static class ArchivableDictionaries {
    private static readonly Guid s_shared = new(0x2544A64E, 0x220D, 0x4D65, 0xB8, 0xD4, 0x61, 0x1B, 0xB5, 0x7B, 0x46, 0xC7);

    extension(CommonObject owner) {
        public ArchivableDictionary AttachedDictionary => owner.UserData.Contains(s_shared) ? owner.UserDictionary : new ArchivableDictionary();
    }

    // --- [STORAGE]

    extension(CodecKind kind) {
        internal string Entry => kind.Map(json: nameof(CodecKind.Json), msgPack: nameof(CodecKind.MsgPack), cbor: nameof(CodecKind.Cbor));
    }

    extension(EncodedBytes content) {
        internal Revision Digest => Revision.Of(ContentDigest.Compute(DigestKind.Xxh128, content.Bytes.Span));

        internal Stored<EncodedBytes> Stored(string key, Instant at, Option<int> version) => new(key, content, content.Digest, at, content.Bytes.Length, version);

        internal Fin<ArchivableDictionary> Dictionary
            => new ArchivableDictionary() is var target && target.Set(content.Kind.Entry, content.Bytes.ToArray())
                ? target
                : Fault.Of(RhinoReason.Declined, content.Kind);
    }

    extension(Stored<EncodedBytes> stored) {
        internal Stored<Unit> Metadata => new(stored.Key, unit, stored.Revision, stored.UpdatedAt, stored.ByteCount, stored.SchemaVersion);
    }

    extension(Option<ArchivableDictionary> parent) {
        internal Fin<Option<ArchivableDictionary>> Nested(string key) => parent.Match(Some: held => held.Find<ArchivableDictionary>(key), None: static () => Option<ArchivableDictionary>.None);
    }

    extension(ArchivableDictionary dictionary) {
        internal Fin<EncodedBytes> Encoded
            => toSeq(CodecKind.Items)
                .Choose(kind => dictionary.TryGetBytes(kind.Entry, out byte[] bytes) ? Some(new EncodedBytes(kind, bytes)) : None)
                .ToArray() switch {
                    [var content] => content,
                    [] => Fault.Of(RhinoReason.Missing, (dictionary.Name, dictionary.Keys)),
                    _ => Fault.Of(DataReason.Unreadable, (dictionary.Name, dictionary.Keys)),
                };

        internal Fin<ArchivableDictionary> Child(string key)
            => dictionary.Find<ArchivableDictionary>(key).Bind(found => found.Match<Fin<ArchivableDictionary>>(
                Some: static held => held,
                None: () => new ArchivableDictionary() is var child && dictionary.Set(key, child)
                    ? child
                    : Fault.Of(DataReason.AccessDenied, (dictionary.Name, key))));

        // --- [VALUES]

        public Fin<Option<T>> Find<T>(string key) where T : notnull
            => (dictionary.TryGetValue(key, out object held), held, typeof(T).IsEnum) switch {
                (false, _, _) => Option<T>.None,
                (true, string text, true) when Enum.TryParse(typeof(T), text, ignoreCase: true, out object? parsed) => Conversions.Cast<T>(parsed, key).Map(Some),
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
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

file sealed class TypeConverterJson<T> : JsonConverter<T> {
    private static readonly TypeConverter s_converter = TypeDescriptor.GetConverter(typeof(T));

    public override T? Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => reader.GetString() is { } text ? (T?)s_converter.ConvertFromInvariantString(text) : default;

    public override void Write(Utf8JsonWriter writer, T value, JsonSerializerOptions options) => writer.WriteStringValue(s_converter.ConvertToInvariantString(value));
}

file sealed class UnicolourJson : JsonConverter<Unicolour> {
    public override Unicolour Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => JsonSerializer.Deserialize<double[]>(ref reader, options) is [var red, var green, var blue, var alpha]
            ? new Unicolour(ColourSpace.RgbLinear, red, green, blue, alpha)
            : throw new JsonException($"{nameof(Unicolour)} holds no linear red, green, blue and alpha");

    public override void Write(Utf8JsonWriter writer, Unicolour value, JsonSerializerOptions options)
        => JsonSerializer.Serialize(writer, new[] { value.RgbLinear.R, value.RgbLinear.G, value.RgbLinear.B, value.Alpha.A }, options);
}

file sealed class LengthUnitJson : JsonConverter<LengthUnit> {
    private sealed record Custom(string Name, double MetersPerUnit);

    public override LengthUnit Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => reader.TokenType is JsonTokenType.StartObject
            ? CustomUnit(JsonElement.ParseValue(ref reader), options)
            : KnownUnit(JsonSerializer.Deserialize<UnitSystem>(ref reader, options));

    public override void Write(Utf8JsonWriter writer, LengthUnit value, JsonSerializerOptions options)
        => (value.ToUnitSystem(out double metersPerUnit) switch {
            UnitSystem.CustomUnits => JsonSerializer.SerializeToElement(new Custom(value.Name, metersPerUnit), options),
            var system => JsonSerializer.SerializeToElement(system, options),
        }).WriteTo(writer);

    private static LengthUnit KnownUnit(UnitSystem system)
        => system switch {
            UnitSystem.None => default,
            UnitSystem.Unset => LengthUnit.Unset,
            _ when LengthUnit.IsKnownLengthUnit(system, out LengthUnit unit) => unit,
            _ => throw new JsonException($"{system} has no length unit"),
        };

    private static LengthUnit CustomUnit(JsonElement item, JsonSerializerOptions options)
        => item.GetPropertyCount() is 0
            ? default
            : item.Deserialize<Custom>(options) switch {
                { } custom => Try.lift(() => LengthUnit.FromCustomUnitSystem(custom.Name, custom.MetersPerUnit)).Run()
                    .IfFail(static error => throw new JsonException("Invalid custom length unit", error.ToException())),
                null => throw new JsonException("Missing custom length unit"),
            };
}
