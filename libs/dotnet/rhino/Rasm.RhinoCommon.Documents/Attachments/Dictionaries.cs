using Microsoft.VisualStudio.Threading;
using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using NodaTime;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Storage.Digests;
using Rasm.Storage.Documents;
using Rasm.Storage.Serialization;
using Rasm.Traversals;
using Rhino;
using Rhino.Collections;
using Rhino.DocObjects;
using Rhino.Runtime;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Documents.Attachments;

// --- [TYPES] ---------------------------------------------------------------------------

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
    private static readonly ConditionalWeakTable<object, AsyncSemaphore> s_access = [];

    public static DictionaryOwner Of<TOwner>(IO<TOwner> acquire, Option<Func<TOwner, IO<Unit>>> commit = default) where TOwner : CommonObject
        => new(
            acquire.Map(static owner => owner.AttachedDictionary),
            edit =>
                from owner in acquire
                from target in IO.lift(() => Optional(owner.UserDictionary).ToFin(Fault.Of(RhinoReason.Unwritable, owner)))
                from edited in Staged(target, edit, static _ => true, commit.Map(write => write(owner)).IfNone(unitIO))
                select edited);

    internal static IO<T> Staged<T>(ArchivableDictionary live, Func<ArchivableDictionary, Fin<T>> edit, Func<T, bool> changed, IO<Unit> commit) {
        return Locked(live, Apply().Uninterrupted);

        IO<T> Apply()
            => from before in IO.lift(live.Clone)
               from staged in IO.lift(before.Clone)
               from result in IO.lift(() => edit(staged))
               from published in when(changed(result), (Replace(staged) >> commit)
                   .Ensuring(outcome => when(outcome.IsFail, Replace(before)))).As()
               select result;

        IO<Unit> Replace(ArchivableDictionary source)
            => IO.lift(() => Fault.Unless(live.ReplaceContentsWith(source), RhinoReason.Declined, source.Name));
    }

    internal static IO<T> Locked<T>(object key, IO<T> work)
        => Scopes.Acquired(IO.liftAsync(environment => s_access.GetValue(key, static _ => new AsyncSemaphore(1)).EnterAsync(environment.Token)))
            .Bind(_ => work).Bracket();

    public IO<Option<T>> Load<T>(DictionaryCodec<T> codec)
        => Read.Bind(source => Locked(source, IO.lift(() => source.Find<ArchivableDictionary>(codec.Name)
            .Map(static found => found.Map(static stored => stored.Clone())))))
            .Bind(stored => IO.lift(() => stored.Traverse(codec.FromDictionary).As()
                .Map(static record => record.Bind(static held => held.Present))));

    public IO<Unit> Save<T>(DictionaryCodec<T> codec, T value)
        => Edit(target => codec.Writable(target)
            .Bind(_ => codec.ToDictionary(value))
            .Bind(record => target.Put(codec.Name, record)));

    public IO<Unit> Remove<T>(DictionaryCodec<T> codec) => Edit(target => codec.Writable(target).Map(_ => ignore(target.Remove(codec.Name))));

    public IO<Unit> Replace(ArchivableDictionary source) => Edit(target => Fault.Unless(target.ReplaceContentsWith(source.Clone()), RhinoReason.Declined, source.Name));
}

public closed record AttachmentAddress : StoreAddress {
    public sealed record Entries(CommonObject Owner, string Name) : AttachmentAddress {
        public Option<Func<CommonObject, IO<Unit>>> Commit { get; init; }
    }

    public sealed record Attached(CommonObject Owner, string Slot, Func<AttachedDocuments> Create) : AttachmentAddress {
        public Option<Func<CommonObject, IO<Unit>>> Commit { get; init; }
    }

    public sealed record UserText(TextOwner Owner, Option<KeyName> Section = default) : AttachmentAddress;

    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => this switch {
            Entries entries => IO.lift<StoreInterpreter>(() => new DictionaryInterpreter(now, entries.Owner, entries.Name, commit: entries.Commit)),
            Attached attached => Scopes.Transfer(attached.Create, data => IO.lift(Conversions.Identified(data.GetType()))
                .Map(StoreInterpreter (_) => new DictionaryInterpreter(now, attached.Owner, attached.Slot, Some(data), attached.Commit))),
            UserText text => IO.lift<StoreInterpreter>(() => new UserTextInterpreter(now, text.Owner, text.Section)),
        };
}

internal sealed class DictionaryInterpreter(
    IO<Instant> now, CommonObject owner, string name, Option<AttachedDocuments> attachment = default, Option<Func<CommonObject, IO<Unit>>> commit = default)
    : StoreInterpreter(now) {
    private const string SchemaKey = "Schema";
    private const string AtKey = "At";

    private readonly Atom<bool> _transferred = Atom(value: false);

    protected override StoreCapabilities Capabilities => StoreCapabilities.Documents | StoreCapabilities.DeleteDocument;

    // --- [OWNERSHIP]

    private IO<T> Hosted<T>(IO<T> work) => IO.lift(() => owner.IsDocumentControlled).Bind(hosted => hosted ? work.OnMainThread : work);

    private IO<T> Write<T>(Func<ArchivableDictionary, Fin<T>> edit)
        => DictionaryOwner.Locked(owner, IO.lift(Existing).Bind(existing => existing.Match(
            Some: root => DictionaryOwner.Staged(root.Dictionary, edit, static _ => true, Published(root.Document)),
            None: () => attachment.Match(
                Some: fresh => _transferred.Value
                    ? IO.fail<T>(Fault.Of(StorageReason.AccessDenied, (Owner: owner.GetType(), Slot: name)))
                    : DictionaryOwner.Staged(fresh.Documents, edit, static _ => true, Attach(fresh)),
                None: () => IO.lift(() => Optional(owner.UserDictionary).ToFin(Fault.Of(StorageReason.AccessDenied, (Owner: owner.GetType(), Slot: name))))
                    .Bind(dictionary => DictionaryOwner.Staged(dictionary, edit, static _ => true, Published(None)))))));

    private IO<Unit> Attach(AttachedDocuments fresh)
        => IO.lift(() => Fault.Unless(owner.UserData.Add(fresh), StorageReason.AccessDenied, (Owner: owner.GetType(), Slot: name)))
            .Bind(_ => _transferred.SwapIO(static _ => true).Map(unit) >> Published(Some(fresh)).Ensuring(result => when(result.IsFail,
                IO.lift(() => Fault.Unless(owner.UserData.Remove(fresh), RhinoReason.Declined, name))
                    >> _transferred.SwapIO(static _ => false).Map(unit)).As()));

    private IO<Unit> Published(Option<AttachedDocuments> document)
        => commit.Map(write => write(owner)).IfNone(unitIO) >> IO.lift(() => document.Iter(static held => held.MarkChanged()));

    // --- [DOCUMENTS]

    protected override Fin<Execution<Option<Stored<EncodedBytes>>>> GetDocument(string collection, string key)
        => Execution.Direct(ReadBucket(collection, bucket => bucket.Find<ArchivableDictionary>(key)
            .Bind(found => found.Traverse(entry => Entry(key, entry)).As())).Map(static result => result.Flatten()));

    protected override Fin<Execution<Revision>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when)
        => from supported in Fault.Unless(when.IsNone, StorageReason.Unsupported, (name, collection, key, when))
           from valid in Fault.Unless(name.Length > 0 && collection.Length > 0 && key.Length > 0, StorageReason.Invalid, (name, collection, key))
           select Execution.Direct(Now.Bind(at => Hosted(Write(staged => Put(staged, collection, key, content, version, at)))));

    protected override Fin<Execution<bool>> DeleteDocument(string collection, string key, Option<Precondition> when)
        => Fault.Unless(when.IsNone, StorageReason.Unsupported, (name, collection, key, when)).Map(_ => Execution.Direct(Hosted(
            from existing in IO.lift(Existing)
            from removed in existing.Traverse(root => DictionaryOwner.Staged(root.Dictionary,
                staged => Bucket(staged, collection).Map(bucket => bucket.Exists(held => held.Remove(key))),
                identity, Published(root.Document))).As()
            select removed.IfNone(noneValue: false))));

    protected override Fin<Execution<Seq<Stored<Unit>>>> ListDocuments(string collection, Page page)
        => ListDocumentValues(collection, page).Map(static plan => plan.Map(static rows => rows.Map(static row => row.Metadata).Strict()));

    protected override Fin<Execution<Seq<Stored<EncodedBytes>>>> ListDocumentValues(string collection, Page page)
        => Execution.Direct(ReadBucket(collection, held => page.Over(held.Keys, identity)
            .Traverse(key => held.Required<ArchivableDictionary>(key).Bind(entry => Entry(key, entry))).As()).Map(static rows => rows.IfNone([])));

    private IO<Option<T>> ReadBucket<T>(string collection, Func<ArchivableDictionary, Fin<T>> read)
        => Hosted(IO.lift(Existing).Bind(found => found.Traverse(root =>
            DictionaryOwner.Locked(root.Dictionary, IO.lift(() => Bucket(root.Dictionary, collection).Bind(bucket => bucket.Traverse(read).As()))))
            .As().Map(static result => result.Flatten())));

    // --- [ENTRIES]

    private Fin<Revision> Put(ArchivableDictionary staged, string collection, string key, EncodedBytes content, Option<int> version, Instant at)
        => from entry in content.Dictionary
           from stamped in Fault.Unless(entry.Set(AtKey, at.ToUnixTimeTicks()) && version.ForAll(schema => entry.Set(SchemaKey, schema)),
               StorageReason.AccessDenied, (name, collection, key))
           from slot in staged.Child(name)
           from bucket in slot.Child(collection)
           from stored in Fault.Unless(bucket.Set(key, entry), StorageReason.AccessDenied, (name, collection, key))
           select content.Digest;

    private Option<(ArchivableDictionary Dictionary, Option<AttachedDocuments> Document)> Existing()
        => attachment.Match(
            Some: data => (owner.HasUserData ? Optional(owner.UserData.Find(data.GetType()) as AttachedDocuments) : None)
                .Map(static held => (held.Documents, Some(held))),
            None: () => owner.TryAttachedDictionary.Map(static dictionary => (dictionary, Option<AttachedDocuments>.None)));

    private Fin<Option<ArchivableDictionary>> Bucket(ArchivableDictionary root, string collection)
        => Some(root).Nested(name).Bind(slot => slot.Nested(collection));

    private static Fin<Stored<EncodedBytes>> Entry(string key, ArchivableDictionary entry)
        => from content in entry.Encoded
           from ticks in entry.Required<long>(AtKey)
           from at in Try.lift(() => Instant.FromUnixTimeTicks(ticks)).Run().MapFail(error => Fault.Of(StorageReason.Unreadable, (key, ticks), inner: error))
           from schema in entry.Find<int>(SchemaKey)
           select content.Stored(key, at, schema);

    // --- [CLEANUP]

    public override ValueTask DisposeAsync() {
        _ = attachment.Filter(_ => !_transferred.Value).Iter(static data => data.Dispose());
        return base.DisposeAsync();
    }
}

file sealed class ColorJson : JsonConverter<Color> {
    public override Color Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        if (reader.TokenType is not JsonTokenType.String || reader.GetString() is not { } text)
            throw new JsonException($"Expected {nameof(Color)} string");
        ReadOnlySpan<char> span = text.AsSpan().Trim();
        if (span.IsEmpty) return Color.Empty;
        if (span[0] is '#')
            return span.Length switch {
                9 when uint.TryParse(span[1..], NumberStyles.AllowHexSpecifier, CultureInfo.InvariantCulture, out uint argb) => Color.FromArgb(unchecked((int)argb)),
                7 when uint.TryParse(span[1..], NumberStyles.AllowHexSpecifier, CultureInfo.InvariantCulture, out uint rgb) => Color.FromArgb(unchecked((int)(0xFF000000u | rgb))),
                _ => throw new JsonException($"Invalid {nameof(Color)} hex value '{text}'"),
            };
        if (span.Contains(',')) {
            Span<System.Range> parts = stackalloc System.Range[5];
            return span.Split(parts, ',', StringSplitOptions.TrimEntries) switch {
                3 when byte.TryParse(span[parts[0]], NumberStyles.Integer, CultureInfo.InvariantCulture, out byte r)
                    && byte.TryParse(span[parts[1]], NumberStyles.Integer, CultureInfo.InvariantCulture, out byte g)
                    && byte.TryParse(span[parts[2]], NumberStyles.Integer, CultureInfo.InvariantCulture, out byte b) => Color.FromArgb(r, g, b),
                4 when byte.TryParse(span[parts[0]], NumberStyles.Integer, CultureInfo.InvariantCulture, out byte a)
                    && byte.TryParse(span[parts[1]], NumberStyles.Integer, CultureInfo.InvariantCulture, out byte r)
                    && byte.TryParse(span[parts[2]], NumberStyles.Integer, CultureInfo.InvariantCulture, out byte g)
                    && byte.TryParse(span[parts[3]], NumberStyles.Integer, CultureInfo.InvariantCulture, out byte b) => Color.FromArgb(a, r, g, b),
                _ => throw new JsonException($"Invalid {nameof(Color)} value '{text}'"),
            };
        }

        return !char.IsAsciiDigit(span[0]) && span[0] is not ('-' or '+') && Enum.TryParse(span, ignoreCase: true, out KnownColor known) && Enum.IsDefined(known)
            ? Color.FromKnownColor(known)
            : throw new JsonException($"Invalid {nameof(Color)} value '{text}'");
    }

    public override void Write(Utf8JsonWriter writer, Color value, JsonSerializerOptions options) {
        if (value.IsEmpty) {
            writer.WriteStringValue("");
            return;
        }

        Span<char> hex = stackalloc char[9];
        hex[0] = '#';
        uint argb = unchecked((uint)value.ToArgb());
        if (!argb.TryFormat(hex[1..], out int written, "X8", CultureInfo.InvariantCulture))
            throw new JsonException($"Failed to format {nameof(Color)}");
        writer.WriteStringValue(hex[..(written + 1)]);
    }
}

file sealed class UnicolourJson : JsonConverter<Unicolour> {
    public override Unicolour Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        if (reader.TokenType is not JsonTokenType.StartArray)
            throw new JsonException($"{nameof(Unicolour)} holds no linear red, green, blue and alpha");
        double red = NextDouble(ref reader, options);
        double green = NextDouble(ref reader, options);
        double blue = NextDouble(ref reader, options);
        double alpha = NextDouble(ref reader, options);
        return reader.Read() && reader.TokenType is JsonTokenType.EndArray
            ? new Unicolour(ColourSpace.RgbLinear, red, green, blue, alpha)
            : throw new JsonException($"{nameof(Unicolour)} holds no linear red, green, blue and alpha");
    }

    public override void Write(Utf8JsonWriter writer, Unicolour value, JsonSerializerOptions options) {
        writer.WriteStartArray();
        RgbLinear linear = value.RgbLinear;
        JsonSerializer.Serialize(writer, linear.R, options);
        JsonSerializer.Serialize(writer, linear.G, options);
        JsonSerializer.Serialize(writer, linear.B, options);
        JsonSerializer.Serialize(writer, value.Alpha.A, options);
        writer.WriteEndArray();
    }

    private static double NextDouble(ref Utf8JsonReader reader, JsonSerializerOptions options)
        => reader.Read()
            ? JsonSerializer.Deserialize<double>(ref reader, options)
            : throw new JsonException($"{nameof(Unicolour)} holds no linear red, green, blue and alpha");
}

file sealed class GeoCoordinateJson : JsonConverter<GeoCoordinate> {
    private static string Key(JsonSerializerOptions options, string name) => options.PropertyNamingPolicy?.ConvertName(name) ?? name;

    public override GeoCoordinate Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        JsonObject? stored = JsonNode.Parse(ref reader) as JsonObject;
        UnitsNet.Angle Field(string name)
            => stored?[Key(options, name)] is { } field ? field.Deserialize<UnitsNet.Angle>(options) : throw new JsonException($"{nameof(GeoCoordinate)} holds no {name}");
        return GeoCoordinate.Validated(Field(nameof(GeoCoordinate.Latitude)), Field(nameof(GeoCoordinate.Longitude)))
            .IfFail(static error => throw new JsonException(error.Message));
    }

    public override void Write(Utf8JsonWriter writer, GeoCoordinate value, JsonSerializerOptions options) {
        writer.WriteStartObject();
        writer.WritePropertyName(Key(options, nameof(GeoCoordinate.Latitude)));
        JsonSerializer.Serialize(writer, value.Latitude, options);
        writer.WritePropertyName(Key(options, nameof(GeoCoordinate.Longitude)));
        JsonSerializer.Serialize(writer, value.Longitude, options);
        writer.WriteEndObject();
    }
}

file sealed class LengthUnitJson : JsonConverter<LengthUnit> {
    private const string NameProperty = "Name";
    private const string MetersPerUnitProperty = "MetersPerUnit";

    public override LengthUnit Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        if (reader.TokenType is JsonTokenType.StartObject) {
            string nameKey = options.PropertyNamingPolicy?.ConvertName(NameProperty) ?? NameProperty;
            string metersKey = options.PropertyNamingPolicy?.ConvertName(MetersPerUnitProperty) ?? MetersPerUnitProperty;
            StringComparison comparison = options.PropertyNameCaseInsensitive ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
            int count = 0;
            Option<string> name = None;
            Option<double> meters = None;
            while (reader.Read() && reader.TokenType is not JsonTokenType.EndObject) {
                if (reader.TokenType is not JsonTokenType.PropertyName || reader.GetString() is not { } property)
                    throw new JsonException("Missing custom length unit property");
                if (!reader.Read()) throw new JsonException("Unexpected end of custom length unit");
                count++;
                if (string.Equals(property, nameKey, comparison)) {
                    if (reader.TokenType is not JsonTokenType.String || reader.GetString() is not { } text)
                        throw new JsonException("Invalid custom length unit name");
                    name = Some(text);
                } else if (string.Equals(property, metersKey, comparison)) {
                    if (reader.TokenType is not JsonTokenType.Number)
                        throw new JsonException("Invalid custom length unit scale");
                    meters = Some(reader.GetDouble());
                } else {
                    switch (options.UnmappedMemberHandling) {
                        case JsonUnmappedMemberHandling.Skip:
                            reader.Skip();
                            break;
                        case JsonUnmappedMemberHandling.Disallow:
                            throw new JsonException($"Unknown custom length unit property '{property}'");
                        default:
                            throw new NotSupportedException(options.UnmappedMemberHandling.ToString());
                    }
                }
            }

            return (reader.TokenType, count) switch {
                (JsonTokenType.EndObject, 0) => default,
                (JsonTokenType.EndObject, _) => name.Bind(heldName => meters.Map(heldMeters => (Name: heldName, Meters: heldMeters))).Match(
                    Some: static custom => Try.lift(() => LengthUnit.FromCustomUnitSystem(custom.Name, custom.Meters)).Run()
                        .IfFail(static error => throw new JsonException("Invalid custom length unit", error.ToException())),
                    None: static () => throw new JsonException("Missing custom length unit")),
                _ => throw new JsonException("Unterminated custom length unit"),
            };
        }

        if (reader.TokenType is JsonTokenType.String)
            return reader.GetString() is { } label && Enum.TryParse(label, ignoreCase: true, out UnitSystem parsed)
                ? KnownUnit(parsed)
                : throw new JsonException("Invalid length unit");
        if (reader.TokenType is JsonTokenType.Number) {
            UnitSystem numeric = (UnitSystem)reader.GetInt32();
            return Enum.IsDefined(numeric) ? KnownUnit(numeric) : throw new JsonException($"{numeric} has no length unit");
        }

        throw new JsonException("Invalid length unit token");
    }

    public override void Write(Utf8JsonWriter writer, LengthUnit value, JsonSerializerOptions options) {
        UnitSystem system = value.ToUnitSystem(out double metersPerUnit);
        if (system is UnitSystem.CustomUnits) {
            string nameKey = options.PropertyNamingPolicy?.ConvertName(NameProperty) ?? NameProperty;
            string metersKey = options.PropertyNamingPolicy?.ConvertName(MetersPerUnitProperty) ?? MetersPerUnitProperty;
            writer.WriteStartObject();
            writer.WriteString(nameKey, value.Name);
            writer.WriteNumber(metersKey, metersPerUnit);
            writer.WriteEndObject();
        } else writer.WriteStringValue(Enum.GetName(system) ?? system.ToString());
    }

    private static LengthUnit KnownUnit(UnitSystem system)
        => system switch {
            UnitSystem.None => default,
            UnitSystem.Unset => LengthUnit.Unset,
            _ when LengthUnit.IsKnownLengthUnit(system, out LengthUnit unit) => unit,
            _ => throw new JsonException($"{system} has no length unit"),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DictionaryCodec {
    public static JsonSerializerOptions Options { get; } = new(StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver { Modifiers = { Cased } })) {
        Converters = { new ColorJson(), new UnicolourJson(), new LengthUnitJson(), new GeoCoordinateJson() },
    };

    public static JsonTypeInfo<T> Info<T>() => (JsonTypeInfo<T>)Options.GetTypeInfo(typeof(T));

    public static DictionaryCodec<T> Of<T>(string name, int version, StoreCodec<T> codec)
        => new(
            name, version,
            value => codec.Encode(value).Bind(static encoded => encoded.Dictionary),
            stored => stored.Encoded.Bind(codec.Decode));

    public static DictionaryCodec<T> Json<T>(string name, int version) => Of<T>(name, version, Info<T>());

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

public static class ArchivableDictionaries {
    private static readonly Guid s_shared = new(0x2544A64E, 0x220D, 0x4D65, 0xB8, 0xD4, 0x61, 0x1B, 0xB5, 0x7B, 0x46, 0xC7);

    extension(CommonObject owner) {
        public Option<ArchivableDictionary> TryAttachedDictionary => owner.HasUserData && owner.UserData.Contains(s_shared) ? Some(owner.UserDictionary) : None;

        public ArchivableDictionary AttachedDictionary => owner.TryAttachedDictionary.IfNone(static () => new ArchivableDictionary());
    }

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
                    _ => Fault.Of(StorageReason.Unreadable, (dictionary.Name, dictionary.Keys)),
                };

        internal Fin<ArchivableDictionary> Child(string key)
            => dictionary.Find<ArchivableDictionary>(key).Bind(found => found.Match<Fin<ArchivableDictionary>>(
                Some: static held => held,
                None: () => new ArchivableDictionary() is var child && dictionary.Set(key, child)
                    ? child
                    : Fault.Of(StorageReason.AccessDenied, (dictionary.Name, key))));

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

        public Fin<Option<TEnum>> FindEnum<TEnum>(string key) where TEnum : struct, Enum
            => !dictionary.ContainsKey(key)
                ? Option<TEnum>.None
                : dictionary.TryGetEnumValue(key, out TEnum direct)
                    ? Some(direct)
                    : dictionary.Find<TEnum>(key);

        public Fin<Unit> PutEnum<TEnum>(string key, TEnum value) where TEnum : struct, Enum
            => Fault.Unless(dictionary.SetEnumValue(key, value), RhinoReason.Declined, key);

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
