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
            Entries { Owner: var owner, Name: var name } => IO.lift(StoreInterpreter () => new DictionaryInterpreter(now, DictionaryOwner.Of(IO.pure(owner)), name)),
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

    protected override Fin<IO<IO<Option<Stored<EncodedBytes>>>>> GetDocument(string collection, string key)
        => owner.Read.Bind(root => IO.lift(() => Bucket(root, collection).Bind(bucket => Found(bucket, key))
                .Traverse(entry => Entry(key, entry))
                .As()))
            .OnMainThread
            .Map(static found => IO.pure(found));

    protected override Fin<IO<IO<Revision>>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when)
        => (from at in Now
            from written in owner.Edit(root =>
                from met in Met(when, root, collection, key)
                from held in Made(root, name)
                from bucket in Made(held, collection)
                from stored in Fault.Unless(
                    new ArchivableDictionary() is var fresh
                        && fresh.Set(content.Kind.Key, content.Bytes.ToArray())
                        && fresh.Set(AtKey, at.ToUnixTimeTicks())
                        && version.ForAll(schema => fresh.Set(SchemaKey, schema))
                        && bucket.Set(key, fresh),
                    DataReason.AccessDenied,
                    (Name: name, Collection: collection, Key: key))
                select stored)
            select Revision.Of(ContentDigest.Compute(DigestKind.Xxh128, content.Bytes.Span)))
            .OnMainThread
            .Map(static written => IO.pure(written));

    protected override Fin<IO<IO<bool>>> DeleteDocument(string collection, string key, Option<Precondition> when)
        => (from root in owner.Read
            from met in IO.lift(() => Met(when, root, collection, key))
            let removed = Bucket(root, collection).Exists(bucket => bucket.ContainsKey(key))
            from edited in iff(removed, owner.Edit(target => ignore(Bucket(target, collection).Map(bucket => bucket.Remove(key)))), IO.pure(unit)).As()
            select removed)
            .OnMainThread
            .Map(static removed => IO.pure(removed));

    protected override Fin<IO<IO<Seq<Stored<Unit>>>>> ListDocuments(string collection, Page page)
        => owner.Read.Bind(root => IO.lift(() => Bucket(root, collection)
                .Map(bucket => page
                    .Over(bucket.Keys, identity)
                    .Traverse(key => Found(bucket, key).ToFin(Fault.Of(DataReason.NotFound, (Name: name, Collection: collection, Key: key)))
                        .Bind(entry => Entry(key, entry))
                        .Map(static stored => new Stored<Unit>(stored.Key, unit, stored.Revision, stored.UpdatedAt, stored.ByteCount, stored.SchemaVersion)))
                    .As())
                .IfNone(static () => Seq<Stored<Unit>>())))
            .OnMainThread
            .Map(static rows => IO.pure(rows));

    // --- [ENTRIES]

    private Fin<Unit> Met(Option<Precondition> when, ArchivableDictionary root, string collection, string key)
        => when
            .Traverse(stated => Bucket(root, collection)
                .Bind(bucket => Found(bucket, key))
                .Traverse(entry => Entry(key, entry))
                .As()
                .Bind(held => stated.Met(held.Map(static stored => stored.Revision), (Name: name, Collection: collection, Key: key))))
            .As()
            .Map(static _ => unit);

    private Option<ArchivableDictionary> Bucket(ArchivableDictionary root, string collection) => Found(root, name).Bind(held => Found(held, collection));

    private static Option<ArchivableDictionary> Found(ArchivableDictionary parent, string name)
        => parent.TryGetDictionary(name, out ArchivableDictionary child) ? Some(child) : None;

    private static Fin<ArchivableDictionary> Made(ArchivableDictionary parent, string name)
        => (Found(parent, name) || (parent.Set(name, new ArchivableDictionary()) ? Found(parent, name) : None)).ToFin(Fault.Of(DataReason.AccessDenied, (Parent: parent.Name, Name: name)));

    private static Fin<Stored<EncodedBytes>> Entry(string key, ArchivableDictionary entry)
        => from content in entry.Encoded.ToFin(Fault.Of(DataReason.Unreadable, (Entry: entry.Name, Keys: toSeq(entry.Keys))))
           from at in entry.TryGetValue(AtKey, out object stamp) && stamp is long ticks
               ? Fin.Succ(Instant.FromUnixTimeTicks(ticks))
               : Fault.Of(DataReason.Unreadable, (Entry: entry.Name, Key: AtKey))
           select new Stored<EncodedBytes>(
               key,
               content,
               Revision.Of(ContentDigest.Compute(DigestKind.Xxh128, content.Bytes.Span)),
               at,
               content.Bytes.Length,
               entry.TryGetInteger(SchemaKey, out int schema) ? Some(schema) : None);
}

internal class UserTextInterpreter(IO<Instant> now, TextOwner owner, Option<KeyName> section) : StoreInterpreter(now) {

    // --- [VALUES]

    protected override Fin<IO<IO<Option<(EncodedBytes Value, Revision Revision)>>>> GetValue(string keyspace, string key)
        => Placed(keyspace, key).Map(place => UserText.Read(owner, place.Section)
            .Map(held => held.Find(place.Entry).Map(static text => Encoding.UTF8.GetBytes(text)).Map(static bytes => (
                Value: new EncodedBytes(CodecKind.Json, bytes),
                Revision: Revision.Of(ContentDigest.Compute(DigestKind.Xxh128, bytes)))))
            .Map(static found => IO.pure(found)));

    protected override Fin<IO<IO<Revision>>> SetValue(string keyspace, string key, EncodedBytes value, Option<Precondition> when, Option<NodaTime.Duration> expiry)
        => (when, expiry, value.Kind == CodecKind.Json) switch {
            ( { IsSome: true }, _, _) or (_, { IsSome: true }, _) or (_, _, false)
                => Fault.Of(DataReason.Unsupported, (owner, Keyspace: keyspace, Key: key, When: when, Expiry: expiry, Content: value.Kind)),
            (_, _, true) => Placed(keyspace, key).Map(place =>
                Written(place.Section, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>>((place.Entry, Some(Encoding.UTF8.GetString(value.Bytes.Span)))))
                    .Map(_ => IO.pure(Revision.Of(ContentDigest.Compute(DigestKind.Xxh128, value.Bytes.Span))))),
        };

    protected override Fin<IO<IO<bool>>> RemoveValue(string keyspace, string key, Option<Precondition> when)
        => Fault.Unless(when.IsNone, DataReason.Unsupported, (owner, Keyspace: keyspace, Key: key, Precondition: when)).Bind(_ => Placed(keyspace, key).Map(place => (
                    from held in UserText.Read(owner, place.Section)
                    from removed in iff(
                            held.ContainsKey(place.Entry),
                            Written(place.Section, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>>((place.Entry, Option<string>.None))),
                            IO.pure(unit))
                        .As()
                    select held.ContainsKey(place.Entry))
                .Map(static removed => IO.pure(removed))));

    protected override Fin<IO<IO<Seq<string>>>> ScanValues(string keyspace, Page page)
        => Placed(keyspace, "").Map(place => UserText.Read(owner, place.Section)
            .Map(held => page.Over(
                held.Keys
                    .AsEnumerable()
                    .Where(entry => entry.StartsWith(place.Entry, StringComparison.OrdinalIgnoreCase))
                    .Select(entry => entry[place.Entry.Length..]),
                identity,
                StringComparison.OrdinalIgnoreCase))
            .Map(static entries => IO.pure(entries)));

    // --- [NOTICES]

    protected override Fin<IO<IO<Source<ChangeNotice>>>> Watch(string channel, Option<string> prefix)
        => Placed(channel, "").Map(static place => place.Section.Map(static name => $"{name}{KeyName.Separator}").IfNone("") + place.Entry).Bind(root => owner switch {
            RhinoDoc doc => Noticed(channel, root, prefix, DocumentEvents.UserTextChanged.In(doc).Feed
                .Map(static args => Seq((args.Key, Optional(args.Document.Strings.GetValue(args.Key)).IsSome ? ChangeKind.Upserted : ChangeKind.Deleted)))),
            RhinoObject held => Noticed(channel, root, prefix, DocumentEvents.AttributesChanged.In(held.Document).Feed
                .Filter(args => args.RhinoObject.Id == held.Id)
                .Map(static args => (Before: UserText.Of(args.OldAttributes.GetUserStrings()), After: UserText.Of(args.NewAttributes.GetUserStrings())))
                .Map(static change => (toSeq(change.Before.Keys) + toSeq(change.After.Keys))
                    .Distinct()
                    .Filter(key => change.Before.Find(key) != change.After.Find(key))
                    .Map(key => (key, change.After.ContainsKey(key) ? ChangeKind.Upserted : ChangeKind.Deleted)))),
            File3dm or ObjectAttributes or GeometryBase or RhinoViewport or Layer or Group or PageViewGroup or DimensionStyle or HatchPattern or Linetype or Material
                => Fault.Of(DataReason.Unsupported, (owner, Channel: channel)),
        });

    private Fin<IO<IO<Source<ChangeNotice>>>> Noticed(string channel, string root, Option<string> prefix, Source<Seq<(string Key, ChangeKind Kind)>> changes)
        => IO.pure(IO.pure(changes.Bind(rows => MonadIO.liftIO<Source, Instant>(Now)
            .Bind(at => Source.lift(rows
                .Filter(row => row.Key.StartsWith(root + prefix.IfNone(""), StringComparison.OrdinalIgnoreCase))
                .Map(row => new ChangeNotice(channel, row.Key[root.Length..], row.Kind, None, at)))))));

    // --- [WRITES]

    protected virtual IO<Unit> Written(Option<KeyName> place, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits) => UserText.Write(owner, edits, place);

    // --- [PLACES]

    private Fin<(Option<KeyName> Section, string Entry)> Placed(string keyspace, string key)
        => (owner is RhinoDoc or File3dm, section) switch {
            (true, { IsNone: true }) => KeyName.Validated(keyspace).Map(name => (Some(name), key)),
            (_, var named) => Fin.Succ((named, $"{keyspace}.{key}")),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DictionaryCodec {
    public static JsonSerializerOptions Options { get; } = new(StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver { Modifiers = { Cased } })) {
        Converters = { new TypeConverterJson<Color>(), new UnicolourJson() },
    };

    public static JsonTypeInfo<T> Info<T>() => (JsonTypeInfo<T>)Options.GetTypeInfo(typeof(T));

    public static DictionaryCodec<T> Of<T>(string name, int version, StoreCodec<T> codec)
        => new(
            name, version,
            value => codec.Encode(value).Bind(encoded => new ArchivableDictionary() is var target && target.Set(encoded.Kind.Key, encoded.Bytes.ToArray())
                ? Fin.Succ(target)
                : Fault.Of(RhinoReason.Declined, (Codec: name, Content: encoded.Kind))),
            stored => stored.Encoded
                .ToFin(Fault.Of(RhinoReason.Missing, (Codec: name, Keys: toSeq(stored.Keys))))
                .Bind(codec.Decode));

    public static DictionaryCodec<T> Json<T>(string name, int version) => Of<T>(name, version, Info<T>());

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
    private static readonly Lazy<Type> s_shared = new(static () => {
        using ObjectAttributes probe = new();
        return probe.UserDictionary.ParentUserData.GetType();
    });

    extension(CommonObject owner) {
        public ArchivableDictionary AttachedDictionary => owner.UserData.Find(s_shared.Value) is UserDictionary held ? held.Dictionary : new ArchivableDictionary();
    }

    extension(ArchivableDictionary dictionary) {
        internal Option<EncodedBytes> Encoded
            => toSeq(CodecKind.Items).Choose(kind => dictionary.TryGetBytes(kind.Key, out byte[] bytes) ? Some(new EncodedBytes(kind, bytes)) : None).Head;

        public Fin<Option<T>> Find<T>(string key) where T : notnull
            => (dictionary.TryGetValue(key, out object held), held, typeof(T).IsEnum) switch {
                (false, _, _) => Fin.Succ(Option<T>.None),
                (true, string text, true) when Enum.TryParse(typeof(T), text, ignoreCase: true, out object? parsed) => Conversions.Cast<T>(parsed, key).Map(Some),
                (true, _, _) => Conversions.Cast<T>(held, key).Map(Some),
            };

        public Fin<T> Required<T>(string key) where T : notnull => dictionary.Find<T>(key).Bind(found => found.ToFin(Fault.Of(RhinoReason.Missing, key)));

        public Fin<Unit> Put<T>(string key, T value) where T : notnull
            => (value switch {
                bool held => Some(dictionary.Set(key, held)),
                byte held => Some(dictionary.Set(key, held)),
                sbyte held => Some(dictionary.Set(key, held)),
                short held => Some(dictionary.Set(key, held)),
                ushort held => Some(dictionary.Set(key, held)),
                int held => Some(dictionary.Set(key, held)),
                uint held => Some(dictionary.Set(key, held)),
                long held => Some(dictionary.Set(key, held)),
                float held => Some(dictionary.Set(key, held)),
                double held => Some(dictionary.Set(key, held)),
                Guid held => Some(dictionary.Set(key, held)),
                string held => Some(dictionary.Set(key, held)),
                Color held => Some(dictionary.Set(key, held)),
                System.Drawing.Point held => Some(dictionary.Set(key, held)),
                PointF held => Some(dictionary.Set(key, held)),
                Rectangle held => Some(dictionary.Set(key, held)),
                RectangleF held => Some(dictionary.Set(key, held)),
                Size held => Some(dictionary.Set(key, held)),
                SizeF held => Some(dictionary.Set(key, held)),
                System.Drawing.Font held => Some(dictionary.Set(key, held)),
                Rhino.Geometry.Interval held => Some(dictionary.Set(key, held)),
                Point2d held => Some(dictionary.Set(key, held)),
                Point3d held => Some(dictionary.Set(key, held)),
                Point4d held => Some(dictionary.Set(key, held)),
                Vector2d held => Some(dictionary.Set(key, held)),
                Vector3d held => Some(dictionary.Set(key, held)),
                BoundingBox held => Some(dictionary.Set(key, held)),
                Ray3d held => Some(dictionary.Set(key, held)),
                Transform held => Some(dictionary.Set(key, held)),
                Plane held => Some(dictionary.Set(key, held)),
                Line held => Some(dictionary.Set(key, held)),
                Point3f held => Some(dictionary.Set(key, held)),
                Vector3f held => Some(dictionary.Set(key, held)),
                ArchivableDictionary held => Some(dictionary.Set(key, held)),
                MeshingParameters held => Some(dictionary.Set(key, held)),
                GeometryBase held => Some(dictionary.Set(key, held)),
                ObjRef held => Some(dictionary.Set(key, held)),
                IEnumerable<bool> held => Some(dictionary.Set(key, held)),
                IEnumerable<byte> held => Some(dictionary.Set(key, held)),
                IEnumerable<sbyte> held => Some(dictionary.Set(key, held)),
                IEnumerable<short> held => Some(dictionary.Set(key, held)),
                IEnumerable<int> held => Some(dictionary.Set(key, held)),
                IEnumerable<float> held => Some(dictionary.Set(key, held)),
                IEnumerable<double> held => Some(dictionary.Set(key, held)),
                IEnumerable<Guid> held => Some(dictionary.Set(key, held)),
                IEnumerable<string> held => Some(dictionary.Set(key, held)),
                IEnumerable<ObjRef> held => Some(dictionary.Set(key, held)),
                IEnumerable<GeometryBase> held => Some(dictionary.Set(key, held)),
                Enum held => Some(dictionary.Set(key, held.ToString())),
                _ => Option<bool>.None,
            }).ToFin(Fault.Of(RhinoReason.Mismatched, (key, typeof(T)))).Bind(set => Fault.Unless(set, RhinoReason.Declined, key));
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
