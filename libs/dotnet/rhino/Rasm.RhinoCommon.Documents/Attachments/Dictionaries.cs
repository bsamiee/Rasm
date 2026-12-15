using System.Collections.Generic;
using System.ComponentModel;
using System.Drawing;
using System.Reflection;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using LanguageExt.ClassInstances;
using NodaTime;
using Rasm.Data;
using Rasm.Data.Documents;
using Rasm.Data.Notices;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Collections;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;
using Rhino.FileIO;
using Rhino.Runtime;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Documents.Attachments;

// --- [MODELS] --------------------------------------------------------------------------

public closed record StoredRecord<T> {
    public sealed record Decoded(T Value) : StoredRecord<T>;

    public sealed record Absent : StoredRecord<T>;

    public sealed record Newer(ArchivableDictionary Raw) : StoredRecord<T>;

    public Option<T> Present
        => this switch {
            Decoded { Value: var value } => Some(value),
            Absent or Newer => None,
        };
}

public sealed record DictionaryCodec<T>(string Name, int Version, Func<T, Fin<ArchivableDictionary>> Encode, Func<ArchivableDictionary, Fin<T>> Decode) {
    public static DictionaryCodec<T> Of(string name, int version, StoreCodec<T> codec)
        => new(
            name, version,
            value => codec.Encode(value).Bind(encoded => new ArchivableDictionary() is var target && target.Set(encoded.GetType().Name, encoded.Bytes.ToArray())
                ? Fin.Succ(target)
                : Fault.Of(RhinoReason.Declined, (Codec: name, Content: encoded.GetType().Name))),
            stored => DictionaryCodec.Encodings.Choose(encoding => stored.TryGetBytes(encoding.Name, out byte[] bytes) ? Some(encoding.Content(bytes)) : None).Head
                .ToFin(Fault.Of(RhinoReason.Missing, (Codec: name, Keys: toSeq(stored.Keys))))
                .Bind(codec.Decode));

    public static DictionaryCodec<T> Json(string name, int version) => Of(name, version, DictionaryCodec.Info<T>());

    public Fin<ArchivableDictionary> ToDictionary(T value) => Encode(value).Map(encoded => ignore((encoded.Name, encoded.Version) = (Name, Version)).Return(encoded));

    internal Fin<Option<ArchivableDictionary>> ToDictionary(StoredRecord<T> record)
        => record switch {
            StoredRecord<T>.Decoded { Value: var value } => ToDictionary(value).Map(Some),
            StoredRecord<T>.Absent => Option<ArchivableDictionary>.None,
            StoredRecord<T>.Newer { Raw: var raw } => Some(raw),
        };

    public Fin<StoredRecord<T>> FromDictionary(ArchivableDictionary stored)
        => stored.Version.CompareTo(Version) switch {
            0 => Decode(stored).Map(static StoredRecord<T> (value) => new StoredRecord<T>.Decoded(value)),
            > 0 => new StoredRecord<T>.Newer(stored),
            < 0 => new StoredRecord<T>.Absent(),
        };

    public Error Refusal(ArchivableDictionary stored) => Fault.Of(RhinoReason.Unreadable, (Name, Stored: stored.Version, Current: Version));
}

public sealed record DictionaryOwner(IO<ArchivableDictionary> Read, Func<Func<ArchivableDictionary, Fin<Unit>>, IO<Unit>> Edit) {
    public static DictionaryOwner Of<TOwner>(IO<TOwner> acquire, Option<Func<TOwner, IO<Unit>>> commit = default) where TOwner : CommonObject
        => new(
            acquire.Map(static owner => owner.AttachedDictionary),
            edit =>
                from owner in acquire
                from edited in IO.lift(() => edit(owner.UserDictionary))
                from committed in commit.Traverse(write => write(owner)).As()
                select edited);

    public IO<Option<T>> Load<T>(DictionaryCodec<T> codec)
        => from source in Read
           from stored in IO.lift(() => source.Find<ArchivableDictionary>(codec.Name))
           from record in IO.lift(stored.Traverse(codec.FromDictionary).As())
           select record.Bind(static held => held.Present);

    public IO<Unit> Save<T>(DictionaryCodec<T> codec, T value)
        => IO.lift(() => codec.ToDictionary(value)).Bind(record => Edit(target =>
            from held in target.Find<ArchivableDictionary>(codec.Name)
            from current in held.Filter(stored => stored.Version > codec.Version).Match(Some: stored => Fin.Fail<Unit>(codec.Refusal(stored)), None: static () => unit)
            from put in target.Put(codec.Name, record)
            select put));

    public IO<Unit> Remove<T>(DictionaryCodec<T> codec) => Edit(target => ignore(target.Remove(codec.Name)));

    public IO<Unit> Replace(ArchivableDictionary source) => Edit(target => ignore(target.ReplaceContentsWith(source.Clone())));
}

public closed record AttachmentAddress : StoreAddress {
    public sealed record Entries(CommonObject Owner, string Name) : AttachmentAddress;

    public sealed record Attached(CommonObject Owner, string Slot, Func<AttachedDocuments> Create) : AttachmentAddress;

    public sealed record UserText(TextOwner Owner, Option<string> Section = default) : AttachmentAddress;

    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => this switch {
            Entries { Owner: var owner, Name: var name } => IO.pure<StoreInterpreter>(new DictionaryInterpreter(now, DictionaryOwner.Of(IO.pure(owner)), name)),
            Attached { Owner: var owner, Slot: var slot, Create: var create } => IO.lift(create).Map(StoreInterpreter (created) => new DictionaryInterpreter(
                now,
                new DictionaryOwner(
                    IO.lift(() => Optional(owner.UserData.Find(created.GetType()) as AttachedDocuments).Map(static held => held.Documents).IfNone(static () => new ArchivableDictionary())),
                    edit => IO.lift(() => (Optional(owner.UserData.Find(created.GetType()) as AttachedDocuments) || (owner.UserData.Add(created) ? Some(created) : None))
                        .ToFin(Fault.Of(DataReason.AccessDenied, (Owner: owner.GetType(), Slot: slot)))
                        .Bind(held => edit(held.Documents)))),
                slot)),
            UserText { Owner: var owner, Section: var section } => IO.lift(() => section.Traverse(KeyName.Validated).As())
                .Map(StoreInterpreter (named) => new UserTextInterpreter(now, owner, named)),
        };
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class DictionaryInterpreter(IO<Instant> now, DictionaryOwner owner, string name) : StoreInterpreter(now) {
    private const string SchemaKey = "Schema";
    private const string AtKey = "At";

    // --- [DOCUMENTS]

    protected override Fin<IO<IO<Option<Stored<EncodedBytes>>>>> GetDocument(string collection, string key, Option<int> maxVersion)
        => owner.Read.Bind(root => IO.lift(() => Found(root, name).Bind(bucket => Found(bucket, collection)).Bind(bucket => Found(bucket, key))
                .Traverse(entry => Entry(entry).Map(stored => stored.Schema.Filter(schema => maxVersion.Exists(max => schema > max)).Match(
                    Some: Stored<EncodedBytes> (version) => new Stored<EncodedBytes>.Newer(key, version, stored.Content, stored.Revision, stored.At, stored.Content.Bytes.Length),
                    None: () => new Stored<EncodedBytes>.Current(key, stored.Content, stored.Revision, stored.At, stored.Content.Bytes.Length, stored.Schema))))
                .As()))
            .OnMainThread
            .Map(static found => IO.pure(found));

    protected override Fin<IO<IO<Revision>>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when)
        => Fault.Unless(when.IsNone, DataReason.Unsupported, (Name: name, Precondition: when)).Bind(_ => Revision.From(ContentDigest.Compute(DigestKind.XxHash128, content.Bytes.Span).Hex).Map(revision =>
                (from at in Now
                 from written in owner.Edit(root =>
                     from bucket in Made(root, name).Bind(held => Made(held, collection))
                     from entry in new ArchivableDictionary() is var fresh
                         && fresh.Set(content.GetType().Name, content.Bytes.ToArray())
                         && fresh.Set(AtKey, at.ToUnixTimeTicks())
                         && version.ForAll(schema => fresh.Set(SchemaKey, schema))
                         && bucket.Set(key, fresh)
                         ? Fin.Succ(unit)
                         : Fault.Of(DataReason.AccessDenied, (Name: name, Collection: collection, Key: key))
                     select entry)
                 select revision)
                .OnMainThread
                .Map(static written => IO.pure(written))));

    protected override Fin<IO<IO<bool>>> DeleteDocument(string collection, string key, Option<Precondition> when)
        => Fault.Unless(when.IsNone, DataReason.Unsupported, (Name: name, Precondition: when)).Map(_ =>
                (from root in owner.Read
                 let removed = Found(root, name).Bind(bucket => Found(bucket, collection)).Exists(bucket => bucket.ContainsKey(key))
                 from edited in iff(
                         removed,
                         owner.Edit(target => ignore(Found(target, name).Bind(bucket => Found(bucket, collection)).Map(bucket => bucket.Remove(key)))),
                         IO.pure(unit))
                     .As()
                 select removed)
                .OnMainThread
                .Map(static removed => IO.pure(removed)));

    protected override Fin<IO<IO<Seq<Stored<Unit>>>>> ListDocuments(string collection, Option<string> prefix, Option<int> limit)
        => owner.Read.Bind(root => IO.lift(() => Found(root, name).Bind(bucket => Found(bucket, collection))
                .Map(bucket => limit
                    .Fold(
                        toSeq(bucket.Keys.Where(key => prefix.ForAll(start => key.StartsWith(start, StringComparison.Ordinal))).Order(StringComparer.Ordinal)),
                        static (rows, count) => rows.Take(count))
                    .Traverse(key => Found(bucket, key).ToFin(Fault.Of(DataReason.NotFound, (Name: name, Collection: collection, Key: key)))
                        .Bind(Entry)
                        .Map(Stored<Unit> (stored) => new Stored<Unit>.Current(key, unit, stored.Revision, stored.At, stored.Content.Bytes.Length, stored.Schema)))
                    .As())
                .IfNone(static () => Fin.Succ(Seq<Stored<Unit>>()))))
            .OnMainThread
            .Map(static rows => IO.pure(rows));

    // --- [ENTRIES]

    private static Option<ArchivableDictionary> Found(ArchivableDictionary parent, string name) => parent.TryGetDictionary(name, out ArchivableDictionary child) ? Some(child) : None;

    private static Fin<ArchivableDictionary> Made(ArchivableDictionary parent, string name)
        => (Found(parent, name) || (parent.Set(name, new ArchivableDictionary()) ? Found(parent, name) : None)).ToFin(Fault.Of(DataReason.AccessDenied, (Parent: parent.Name, Name: name)));

    private static Fin<(EncodedBytes Content, Option<int> Schema, Instant At, Revision Revision)> Entry(ArchivableDictionary entry)
        => from content in DictionaryCodec.Encodings.Choose(encoding => entry.TryGetBytes(encoding.Name, out byte[] bytes) ? Some(encoding.Content(bytes)) : None).Head
               .ToFin(Fault.Of(DataReason.Unreadable, (Entry: entry.Name, Keys: toSeq(entry.Keys))))
           from at in entry.TryGetValue(AtKey, out object stamp) && stamp is long ticks
               ? Fin.Succ(Instant.FromUnixTimeTicks(ticks))
               : Fault.Of(DataReason.Unreadable, (Entry: entry.Name, Key: AtKey))
           from revision in Revision.From(ContentDigest.Compute(DigestKind.XxHash128, content.Bytes.Span).Hex)
           select (content, entry.TryGetInteger(SchemaKey, out int schema) ? Some(schema) : None, at, revision);
}

internal class UserTextInterpreter(IO<Instant> now, TextOwner owner, Option<KeyName> section) : StoreInterpreter(now) {
    private const char ScopeSeparator = '.';

    // --- [VALUES]

    protected override Fin<IO<IO<Option<EncodedBytes>>>> GetValue(string scope, string key)
        => Placed(scope, key).Map(place => UserText.Read(owner, place.Section)
            .Map(held => held.Find(place.Entry).Map(static text => (EncodedBytes)new EncodedBytes.Json(Encoding.UTF8.GetBytes(text))))
            .Map(static found => IO.pure(found)));

    protected override Fin<IO<IO<Unit>>> SetValue(string scope, string key, EncodedBytes value, Option<Precondition> when, Option<NodaTime.Duration> expiry)
        => (when, expiry, value) switch {
            ( { IsSome: true }, _, _) or (_, { IsSome: true }, _) or (_, _, EncodedBytes.MsgPack or EncodedBytes.Cbor)
                => Fault.Of(DataReason.Unsupported, (owner, Scope: scope, Key: key, When: when, Expiry: expiry, Content: value.GetType())),
            (_, _, EncodedBytes.Json { Bytes: var bytes }) => Placed(scope, key).Map(place =>
                Written(place.Section, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>>((place.Entry, Some(Encoding.UTF8.GetString(bytes.Span)))))
                    .Map(static written => IO.pure(written))),
        };

    protected override Fin<IO<IO<bool>>> RemoveValue(string scope, string key, Option<Precondition> when)
        => Fault.Unless(when.IsNone, DataReason.Unsupported, (owner, Scope: scope, Key: key, Precondition: when)).Bind(_ => Placed(scope, key).Map(place => (
                    from held in UserText.Read(owner, place.Section)
                    from removed in iff(
                            held.ContainsKey(place.Entry),
                            Written(place.Section, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>>((place.Entry, Option<string>.None))),
                            IO.pure(unit))
                        .As()
                    select held.ContainsKey(place.Entry))
                .Map(static removed => IO.pure(removed))));

    protected override Fin<IO<IO<Seq<string>>>> ScanValues(string scope, Option<string> prefix, Option<int> limit)
        => Placed(scope, string.Empty).Map(place => UserText.Read(owner, place.Section)
            .Map(held => limit.Fold(
                toSeq(held.Keys
                    .Where(entry => entry.StartsWith(place.Entry, StringComparison.OrdinalIgnoreCase))
                    .Select(entry => entry[place.Entry.Length..])
                    .Where(entry => prefix.ForAll(start => entry.StartsWith(start, StringComparison.OrdinalIgnoreCase)))
                    .Order(StringComparer.Ordinal)),
                static (rows, count) => rows.Take(count)))
            .Map(static entries => IO.pure(entries)));

    // --- [NOTICES]

    protected override Fin<IO<IO<Source<ChangeNotice>>>> Watch(string channel, Option<string> prefix)
        => owner switch {
            RhinoDoc doc => Noticed(channel, prefix, DocumentEvents.UserTextChanged.In(doc).Source
                .Map(static args => Seq((args.Key, Optional(args.Document.Strings.GetValue(args.Key)).IsSome ? ChangeKind.Upserted : ChangeKind.Deleted)))),
            RhinoObject held => Noticed(channel, prefix, DocumentEvents.AttributesChanged.In(held.Document).Source
                .Filter(args => args.RhinoObject.Id == held.Id)
                .Map(static args => (Before: UserText.Of(args.OldAttributes.GetUserStrings()), After: UserText.Of(args.NewAttributes.GetUserStrings())))
                .Map(static change => (toSeq(change.Before.Keys) + toSeq(change.After.Keys))
                    .Distinct()
                    .Filter(key => change.Before.Find(key) != change.After.Find(key))
                    .Map(key => (key, change.After.ContainsKey(key) ? ChangeKind.Upserted : ChangeKind.Deleted)))),
            File3dm or ObjectAttributes or GeometryBase or RhinoViewport or Layer or Group or PageViewGroup or DimensionStyle or HatchPattern or Linetype or Material
                => Fault.Of(DataReason.Unsupported, (owner, Channel: channel)),
        };

    private Fin<IO<IO<Source<ChangeNotice>>>> Noticed(string channel, Option<string> prefix, Source<Seq<(string Key, ChangeKind Kind)>> changes)
        => IO.pure(IO.pure(changes.Bind(rows => MonadIO.liftIO<Source, Instant>(Now)
            .Bind(at => Source.lift(rows
                .Filter(row => prefix.ForAll(start => row.Key.StartsWith(start, StringComparison.OrdinalIgnoreCase)))
                .Map(row => new ChangeNotice(channel, row.Key, row.Kind, None, at)))))));

    // --- [WRITES]

    protected virtual IO<Unit> Written(Option<KeyName> place, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits) => UserText.Write(owner, edits, place);

    // --- [PLACES]

    private Fin<(Option<KeyName> Section, string Entry)> Placed(string scope, string key)
        => (owner is RhinoDoc or File3dm, section) switch {
            (true, { IsNone: true }) => KeyName.Validated(scope).Map(name => (Some(name), key)),
            (_, var named) => Fin.Succ((named, $"{scope}{ScopeSeparator}{key}")),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DictionaryCodec {
    public static JsonSerializerOptions Options { get; } = new(StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver { Modifiers = { Cased } })) {
        Converters = { new TypeConverterJson<Color>(), new UnicolourJson() },
    };

    internal static Seq<(string Name, Func<ReadOnlyMemory<byte>, EncodedBytes> Content)> Encodings { get; } = [
        (nameof(EncodedBytes.Json), static bytes => new EncodedBytes.Json(bytes)),
        (nameof(EncodedBytes.MsgPack), static bytes => new EncodedBytes.MsgPack(bytes)),
        (nameof(EncodedBytes.Cbor), static bytes => new EncodedBytes.Cbor(bytes)),
    ];

    public static JsonTypeInfo<T> Info<T>() => (JsonTypeInfo<T>)Options.GetTypeInfo(typeof(T));

    private static void Cased(JsonTypeInfo info)
        => info.PolymorphismOptions ??= (info is { Kind: JsonTypeInfoKind.Object, Type.IsAbstract: true }
                ? toSeq(info.Type.GetNestedTypes(BindingFlags.Public | BindingFlags.NonPublic))
                    .Map(nested => info.Type.IsGenericType ? nested.MakeGenericType(info.Type.GenericTypeArguments) : nested)
                    .Filter(nested => nested.IsSealed && nested.IsAssignableTo(info.Type))
                    .Strict()
                : []) switch {
            { IsEmpty: true } => null,
                    var cases => cases.Fold(new JsonPolymorphismOptions(), static (options, nested) => fun(() => options.DerivedTypes.Add(new JsonDerivedType(nested, nested.Name)))().Return(options)),
                };

    public static Fin<T> Decoded<T>(string name, Func<T?> read)
        => Try.lift(read).Run()
            .MapFail(error => error.HasException<JsonException>() || error.HasException<NotSupportedException>() ? Fault.Of(RhinoReason.Unreadable, name, inner: error) : error)
            .Bind(value => value is { } held ? Fin.Succ(held) : Fault.Of(RhinoReason.Missing, name));
}

public static class ArchivableDictionaries {
    extension(ArchivableDictionary dictionary) {
        public Fin<Option<T>> Find<T>(string key) where T : notnull
            => dictionary.TryGetValue(key, out object held) ? Conversions.Cast<T>(held, key).Map(Some) : Option<T>.None;

        public Fin<T> Required<T>(string key) where T : notnull
            => dictionary.TryGetValue(key, out object held) ? Conversions.Cast<T>(held, key) : Fault.Of(RhinoReason.Missing, key);

        public Fin<Unit> Put<T>(string key, T value) where T : notnull
            => s_setters.TryGetValue(typeof(T), out Delegate? held) && held is Func<ArchivableDictionary, string, T, bool> set
                ? Fault.Unless(set(dictionary, key, value), RhinoReason.Declined, key)
                : Fault.Of(RhinoReason.Mismatched, key);
    }

    extension(CommonObject owner) {
        public ArchivableDictionary AttachedDictionary => owner.UserData.Contains(typeof(UserDictionary).GUID) ? owner.UserDictionary : new ArchivableDictionary();
    }

    private static readonly FrozenDictionary<Type, Delegate> s_setters = new[] {
        Setter<bool>(static (target, key, value) => target.Set(key, value)),
        Setter<byte>(static (target, key, value) => target.Set(key, value)),
        Setter<sbyte>(static (target, key, value) => target.Set(key, value)),
        Setter<short>(static (target, key, value) => target.Set(key, value)),
        Setter<ushort>(static (target, key, value) => target.Set(key, value)),
        Setter<int>(static (target, key, value) => target.Set(key, value)),
        Setter<uint>(static (target, key, value) => target.Set(key, value)),
        Setter<long>(static (target, key, value) => target.Set(key, value)),
        Setter<float>(static (target, key, value) => target.Set(key, value)),
        Setter<double>(static (target, key, value) => target.Set(key, value)),
        Setter<Guid>(static (target, key, value) => target.Set(key, value)),
        Setter<string>(static (target, key, value) => target.Set(key, value)),
        Setter<IEnumerable<bool>>(static (target, key, value) => target.Set(key, value)),
        Setter<IEnumerable<byte>>(static (target, key, value) => target.Set(key, value)),
        Setter<IEnumerable<sbyte>>(static (target, key, value) => target.Set(key, value)),
        Setter<IEnumerable<short>>(static (target, key, value) => target.Set(key, value)),
        Setter<IEnumerable<int>>(static (target, key, value) => target.Set(key, value)),
        Setter<IEnumerable<float>>(static (target, key, value) => target.Set(key, value)),
        Setter<IEnumerable<double>>(static (target, key, value) => target.Set(key, value)),
        Setter<IEnumerable<Guid>>(static (target, key, value) => target.Set(key, value)),
        Setter<IEnumerable<string>>(static (target, key, value) => target.Set(key, value)),
        Setter<Color>(static (target, key, value) => target.Set(key, value)),
        Setter<System.Drawing.Point>(static (target, key, value) => target.Set(key, value)),
        Setter<PointF>(static (target, key, value) => target.Set(key, value)),
        Setter<Rectangle>(static (target, key, value) => target.Set(key, value)),
        Setter<RectangleF>(static (target, key, value) => target.Set(key, value)),
        Setter<Size>(static (target, key, value) => target.Set(key, value)),
        Setter<SizeF>(static (target, key, value) => target.Set(key, value)),
        Setter<System.Drawing.Font>(static (target, key, value) => target.Set(key, value)),
        Setter<Rhino.Geometry.Interval>(static (target, key, value) => target.Set(key, value)),
        Setter<Point2d>(static (target, key, value) => target.Set(key, value)),
        Setter<Point3d>(static (target, key, value) => target.Set(key, value)),
        Setter<Point4d>(static (target, key, value) => target.Set(key, value)),
        Setter<Vector2d>(static (target, key, value) => target.Set(key, value)),
        Setter<Vector3d>(static (target, key, value) => target.Set(key, value)),
        Setter<BoundingBox>(static (target, key, value) => target.Set(key, value)),
        Setter<Ray3d>(static (target, key, value) => target.Set(key, value)),
        Setter<Transform>(static (target, key, value) => target.Set(key, value)),
        Setter<Plane>(static (target, key, value) => target.Set(key, value)),
        Setter<Line>(static (target, key, value) => target.Set(key, value)),
        Setter<Point3f>(static (target, key, value) => target.Set(key, value)),
        Setter<Vector3f>(static (target, key, value) => target.Set(key, value)),
        Setter<ArchivableDictionary>(static (target, key, value) => target.Set(key, value)),
        Setter<MeshingParameters>(static (target, key, value) => target.Set(key, value)),
        Setter<GeometryBase>(static (target, key, value) => target.Set(key, value)),
        Setter<ObjRef>(static (target, key, value) => target.Set(key, value)),
        Setter<IEnumerable<ObjRef>>(static (target, key, value) => target.Set(key, value)),
        Setter<IEnumerable<GeometryBase>>(static (target, key, value) => target.Set(key, value)),
    }.ToFrozenDictionary();

    private static KeyValuePair<Type, Delegate> Setter<T>(Func<ArchivableDictionary, string, T, bool> set) => new(typeof(T), set);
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
