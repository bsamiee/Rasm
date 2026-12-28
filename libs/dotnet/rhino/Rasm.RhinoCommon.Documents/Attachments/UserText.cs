using System.Buffers;
using System.Collections.Generic;
using System.Collections.Specialized;
using System.Text;
using System.Text.Json;
using LanguageExt.ClassInstances;
using NodaTime;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.States;
using Rasm.Storage.Digests;
using Rasm.Storage.Documents;
using Rasm.Storage.Serialization;
using Rasm.Storage.Watching;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Attachments;

// --- [TYPES] ---------------------------------------------------------------------------

[ValueObject<string>(EqualityComparisonOperators = OperatorsGeneration.DefaultWithKeyTypeOverloads, ComparisonOperators = OperatorsGeneration.DefaultWithKeyTypeOverloads)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class KeyName {
    internal const char Separator = '\\';

    [MethodShape]
    public static Fin<KeyName> Validated(string value) => TryCreate(value, out KeyName? name, out Fault<RhinoReason>? fault) ? name : fault;

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref string value)
        => validationError = Qualified(value) ? null : Fault.Of(RhinoReason.Unqualified, value);

    internal static bool Qualified(string value)
        => value.Length > 0 && !value.Contains(Separator, StringComparison.Ordinal) && !value.Contains('\0', StringComparison.Ordinal);
}

public sealed record SnapshotText(SnapshotTable Table, StateName Name);

public readonly union TextOwner(
    RhinoDoc, File3dm, RhinoObject, ObjectAttributes, GeometryBase, RhinoViewport, Layer, Group, PageViewGroup, DimensionStyle, HatchPattern, Linetype, Material,
    InstanceDefinitionGeometry, File3dmNamedSnapshot, SnapshotText);

public sealed record UserTextAddress(TextOwner Owner, Option<KeyName> Section = default) : StoreAddress {
    protected override IO<StoreInterpreter> Connect(IO<Instant> now) => IO.lift<StoreInterpreter>(() => new UserTextInterpreter(now, Owner, Section));
}

internal class UserTextInterpreter(IO<Instant> now, TextOwner owner, Option<KeyName> section) : StoreInterpreter(now) {
    private const char Joint = '.';
    private const string SchemaProperty = "schema";
    private const string TimeProperty = "at";
    private const string ContentProperty = "content";

    protected override StoreCapabilities Capabilities
        => StoreCapabilities.Documents | StoreCapabilities.DeleteDocument | StoreCapabilities.Values
            | (owner is RhinoDoc or RhinoObject ? StoreCapabilities.Watch | StoreCapabilities.ReadyWatch : StoreCapabilities.None);

    protected virtual IO<T> Access<T>(IO<T> work) => work;

    protected virtual IO<bool> Written(Option<KeyName> place, string key, Option<string> value)
        => UserText.Apply(owner, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>>((key, value)), place);

    private Fin<(Option<KeyName> Section, string Entry)> Placed(string keyspace, string key, bool hasKey = false)
        => (owner is RhinoDoc or File3dm, section) switch {
            (true, _) when hasKey && !KeyName.Qualified(key) => Fault.Of(RhinoReason.Unqualified, key),
            (_, _) when keyspace.Contains('\0', StringComparison.Ordinal) || key.Contains('\0', StringComparison.Ordinal)
                => Fault.Of(RhinoReason.Unqualified, (keyspace, key)),
            (true, { IsNone: true }) => KeyName.Validated(keyspace).Map(name => (Section: Some(name), Entry: key)),
            (false, { IsSome: true }) => Fault.Of(RhinoReason.Unsupported, (owner, section)),
            (_, var named) => Fault.Unless(!keyspace.Contains(Joint, StringComparison.Ordinal), RhinoReason.Unqualified, keyspace)
                .Map(_ => (Section: named, Entry: $"{keyspace}{Joint}{key}")),
        };

    private IO<Seq<(string Key, string Text)>> Listed(Option<KeyName> place, string prefix, Page page, StringComparison order)
        => Access(UserText.Read(owner, place)).Map(held => page.Over(
            held.AsEnumerable<(string Key, string Text)>().Where(row => row.Key.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
                .Select(row => (Key: row.Key[prefix.Length..], row.Text)),
            static row => row.Key, order));

    // --- [DOCUMENTS]

    protected override Fin<Execution<Option<Stored<EncodedBytes>>>> GetDocument(string collection, string key)
        => Placed(collection, key, hasKey: true).Map(place => Execution.Direct(Access(UserText.Get(owner, place.Entry, place.Section))
            .Bind(found => IO.lift(() => found.Traverse(text => Opened(key, text)).As()))));

    protected override Fin<Execution<Revision>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when)
        => from supported in Fault.Unless(when.IsNone && content.Kind == CodecKind.Json, StorageReason.Unsupported, (owner, collection, key, when, content.Kind))
           from place in Placed(collection, key, hasKey: true)
           from payload in Try.lift(() => {
               using JsonDocument parsed = JsonDocument.Parse(content.Bytes);
               return new EncodedBytes(CodecKind.Json, Encoding.UTF8.GetBytes(parsed.RootElement.GetRawText()));
           }).Run().MapFail(error => Fault.Of(StorageReason.Unreadable, (owner, collection, key), inner: error))
           select Execution.Direct(
               from time in Now
               from saved in Access(Written(place.Section, place.Entry, Some(Enveloped(time, version, payload.Bytes.Span))))
               select payload.Digest);

    protected override Fin<Execution<bool>> DeleteDocument(string collection, string key, Option<Precondition> when) => RemoveValue(collection, key, when);

    protected override Fin<Execution<Seq<Stored<Unit>>>> ListDocuments(string collection, Page page)
        => ListDocumentValues(collection, page).Map(static plan => plan.Map(static rows => rows.Map(static row => row.Metadata).Strict()));

    protected override Fin<Execution<Seq<Stored<EncodedBytes>>>> ListDocumentValues(string collection, Page page)
        => Placed(collection, "").Map(place => Execution.Direct(Listed(place.Section, place.Entry, page, StringComparison.Ordinal)
            .Bind(rows => IO.lift(() => rows.Traverse(row => Opened(row.Key, row.Text)).As()))));

    private static string Enveloped(Instant at, Option<int> version, ReadOnlySpan<byte> payload) {
        ArrayBufferWriter<byte> buffer = new();
        using (Utf8JsonWriter writer = new(buffer)) {
            writer.WriteStartObject();
            _ = version.Iter(schema => writer.WriteNumber(SchemaProperty, schema));
            writer.WriteNumber(TimeProperty, at.ToUnixTimeTicks());
            writer.WritePropertyName(ContentProperty);
            writer.WriteRawValue(payload, skipInputValidation: true);
            writer.WriteEndObject();
        }

        return Encoding.UTF8.GetString(buffer.WrittenSpan);
    }

    private Fin<Stored<EncodedBytes>> Opened(string key, string text)
        => Try.lift(() => {
            using JsonDocument envelope = JsonDocument.Parse(text);
            JsonElement root = envelope.RootElement;
            EncodedBytes content = new(CodecKind.Json, Encoding.UTF8.GetBytes(root.GetProperty(ContentProperty).GetRawText()));
            return content.Stored(key, Instant.FromUnixTimeTicks(root.GetProperty(TimeProperty).GetInt64()),
                root.TryGetProperty(SchemaProperty, out JsonElement schema) ? Some(schema.GetInt32()) : None);
        }).Run().MapFail(error => Fault.Of(StorageReason.Unreadable, (owner, key), inner: error));

    // --- [VALUES]

    protected override Fin<Execution<Option<(EncodedBytes Value, Revision Revision)>>> GetValue(string keyspace, string key)
        => Placed(keyspace, key, hasKey: true).Map(place => Execution.Direct(Access(UserText.Get(owner, place.Entry, place.Section))
            .Map(found => found.Map(static text => new EncodedBytes(CodecKind.Json, Encoding.UTF8.GetBytes(text)))
                .Map(static content => (Value: content, Revision: content.Digest)))));

    protected override Fin<Execution<Revision>> SetValue(string keyspace, string key, EncodedBytes value, Option<Precondition> when, Option<NodaTime.Duration> expiry)
        => from supported in Fault.Unless(when.IsNone && expiry.IsNone && value.Kind == CodecKind.Json,
               StorageReason.Unsupported, (owner, keyspace, key, when, expiry, value.Kind))
           from place in Placed(keyspace, key, hasKey: true)
           from text in UserText.StorageText(value.Bytes)
           select Execution.Direct(Access(Written(place.Section, place.Entry, Some(text))).Map(_ => value.Digest));

    protected override Fin<Execution<bool>> RemoveValue(string keyspace, string key, Option<Precondition> when)
        => from supported in Fault.Unless(when.IsNone, StorageReason.Unsupported, (owner, keyspace, key, when))
           from place in Placed(keyspace, key, hasKey: true)
           select Execution.Direct(Access(Written(place.Section, place.Entry, None)));

    protected override Fin<Execution<Seq<string>>> ScanValues(string keyspace, Page page)
        => Placed(keyspace, "").Map(place => Execution.Direct(Listed(place.Section, place.Entry, page, StringComparison.OrdinalIgnoreCase)
            .Map(static rows => rows.Map(static row => row.Key).Strict())));

    // --- [NOTICES]

    protected override Fin<Execution<WatchSubscription>> OpenWatch(string channel, Option<string> prefix)
        => Placed(channel, "").Bind(place => {
            string root = place.Section.Map(static name => $"{name}{KeyName.Separator}").IfNone("") + place.Entry;
            Fin<IO<HostEvent<Seq<(string Key, ChangeKind Kind)>>>> changes = owner switch {
                RhinoDoc doc => IO.lift<HostEvent<Seq<(string Key, ChangeKind Kind)>>>(() => DocumentEvents.UserTextChanged.In(doc).Choose(args =>
                    args.Key is not { Length: > 0 } ? Some(Seq(("", ChangeKind.Invalidated)))
                    : args.Key.StartsWith(root, StringComparison.OrdinalIgnoreCase)
                        ? Some(Seq((args.Key[root.Length..], Kind(Conversions.Present(args.Document.Strings.GetValue(args.Key)).IsSome))))
                        : None)),
                RhinoObject held => IO.lift(() => ObjectChanges(held, root)),
                File3dm or ObjectAttributes or GeometryBase or RhinoViewport or Layer or Group or PageViewGroup or DimensionStyle or HatchPattern or Linetype or Material
                    or InstanceDefinitionGeometry or File3dmNamedSnapshot or SnapshotText
                    => Fault.Of(StorageReason.Unsupported, (owner, Channel: channel)),
            };

            return changes.Map(source => Execution.Direct(WatchSubscription.FromEvents<(string Key, ChangeKind Kind)>(
                channel, prefix, deliver => source.OnMainThread
                    .Bind(raised => raised.Observe(rows => rows.Iter(row => deliver(Some(row))))),
                row => Now.Map(at => row.Match(
                    Some: held => new ChangeNotice(channel, held.Key, held.Kind, None, at),
                    None: () => new ChangeNotice(channel, "", ChangeKind.Invalidated, None, at))),
                comparison: StringComparison.OrdinalIgnoreCase)));
        });

    private static HostEvent<Seq<(string Key, ChangeKind Kind)>> ObjectChanges(RhinoObject owner, string root) {
        RhinoDoc doc = owner.Document;
        Guid id = owner.Id;
        return DocumentEvents.AttributesChanged.In(doc).Choose(args => args.RhinoObject.Id == id
                ? Some(Diff(args.OldAttributes, args.NewAttributes))
                : None)
            + (DocumentEvents.ObjectAdded.In(doc) + DocumentEvents.ObjectDeleted.In(doc)
                + DocumentEvents.ObjectUndeleted.In(doc))
                .Choose(args => args.ObjectId == id ? Some(Seq((Key: "", Kind: ChangeKind.Invalidated))) : None);

        Seq<(string Key, ChangeKind Kind)> Diff(ObjectAttributes before, ObjectAttributes after) {
            HashMap<EqStringOrdinalIgnoreCase, string, string> oldMap = before.UserStringCount > 0 ? UserText.Of(before.GetUserStrings()) : [];
            HashMap<EqStringOrdinalIgnoreCase, string, string> newMap = after.UserStringCount > 0 ? UserText.Of(after.GetUserStrings()) : [];
            return toSeq(Enumerable.Union(oldMap.Keys, newMap.Keys, StringComparer.OrdinalIgnoreCase))
                .Filter(key => key.StartsWith(root, StringComparison.OrdinalIgnoreCase) && oldMap.Find(key) != newMap.Find(key))
                .Map(key => (key[root.Length..], Kind(newMap.ContainsKey(key)))).Strict();
        }
    }

    private static ChangeKind Kind(bool present) => present ? ChangeKind.Upserted : ChangeKind.Deleted;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class UserText {
    private sealed record Entries(
        Func<string, Fin<Option<string>>> Get, Func<HashMap<EqStringOrdinalIgnoreCase, string, string>> Read, Func<Seq<(string Key, Option<string> Value)>, IO<Unit>> Write);

    private static readonly UTF8Encoding s_utf8 = new(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: true);

    // --- [CONVERSIONS]

    extension(EncodedBytes content) {
        internal Revision Digest => Revision.Of(ContentDigest.Compute(DigestKind.Xxh128, content.Bytes.Span));

        internal Stored<EncodedBytes> Stored(string key, Instant at, Option<int> version) => new(key, content, content.Digest, at, content.Bytes.Length, version);
    }

    extension(Stored<EncodedBytes> stored) {
        internal Stored<Unit> Metadata => new(stored.Key, unit, stored.Revision, stored.UpdatedAt, stored.ByteCount, stored.SchemaVersion);
    }

    internal static Fin<string> StorageText(ReadOnlyMemory<byte> bytes)
        => Try.lift(() => s_utf8.GetString(bytes.Span)).Run()
            .MapFail(error => Fault.Of(StorageReason.Unreadable, bytes.Length, inner: error))
            .Bind(text => text.Length > 0 && !text.Contains('\0', StringComparison.Ordinal)
                ? Fin.Succ(text)
                : Fault.Of(StorageReason.Unreadable, bytes.Length));

    public static HashMap<EqStringOrdinalIgnoreCase, string, string> Of(NameValueCollection bag)
        => toHashMap<EqStringOrdinalIgnoreCase, string, string>(Conversions.Rows(bag.AllKeys).Choose(key => Conversions.Present(bag[key]).Map(value => (key, value))));

    public static HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> Replacing(
        HashMap<EqStringOrdinalIgnoreCase, string, string> held, HashMap<EqStringOrdinalIgnoreCase, string, string> desired)
        => held.Map(static _ => Option<string>.None).Union(desired.Map(static value => Some(value)), static (_, _, value) => value);

    // --- [READS]

    public static IO<Seq<KeyName>> Sections(TextOwner owner)
        => Hosted(owner, IO.lift(() => owner switch {
            RhinoDoc doc => Conversions.Rows(doc.Strings.GetKeyNames()).Traverse(KeyName.Validated).As(),
            File3dm file => Conversions.Rows(file.Strings.GetKeyNames()).Traverse(KeyName.Validated).As(),
            RhinoObject or ObjectAttributes or GeometryBase or RhinoViewport or Layer or Group or PageViewGroup or DimensionStyle or HatchPattern or Linetype or Material
                or InstanceDefinitionGeometry or File3dmNamedSnapshot or SnapshotText
                => Fault.Of(RhinoReason.Unsupported, (Owner: owner, Sections: true)),
        }));

    public static IO<Option<string>> Get(TextOwner owner, string key, Option<KeyName> section = default)
        => Hosted(owner, IO.lift(() => Opened(owner, section).Bind(entries => entries.Get(key))));

    public static IO<HashMap<EqStringOrdinalIgnoreCase, string, string>> Read(TextOwner owner, Option<KeyName> section = default)
        => Hosted(owner, IO.lift(() => Opened(owner, section).Map(static entries => entries.Read())));

    // --- [WRITES]

    public static IO<Unit> Write(TextOwner owner, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits, Option<KeyName> section = default)
        => Apply(owner, edits, section).Map(unit);

    public static IO<Unit> Write(RhinoDoc doc, Material live, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits)
        => (from staged in use(static () => new Material())
            from copied in IO.lift(() => staged.CopyFrom(live))
            from changed in Apply(staged, edits, None)
            from saved in when(changed, Calls.Accepted(() => doc.Materials.Modify(staged, live.Index, quiet: true))).As()
            select unit).Bracket().OnMainThread;

    public static Step<T> Staged<T>(HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits, Func<T, TextOwner> owner) where T : class
        => new(target => Apply(owner(target), edits, None).Map(_ => target), edits) {
            Holds = Some<Func<T, bool>>(target => Opened(owner(target), None).Exists(entries => Changed(entries.Read(), edits).IsEmpty)),
        };

    internal static IO<bool> Apply(TextOwner owner, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits, Option<KeyName> section)
        => Hosted(owner, (
            from entries in IO.lift(() => Opened(owner, section))
            from held in IO.lift(entries.Read)
            let changes = Changed(held, edits)
            let write = entries.Write(changes)
            from written in unless(changes.IsEmpty, owner is RhinoDoc
                ? EditTransaction.Recorded(write, _ => entries.Write(changes.Map(edit => (edit.Key, held.Find(edit.Key))).Strict()))
                : write).As()
            select !changes.IsEmpty));

    private static Seq<(string Key, Option<string> Value)> Changed(
        HashMap<EqStringOrdinalIgnoreCase, string, string> held, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits)
        => toSeq<(string Key, Option<string> Value)>(edits)
            .Map(static edit => (edit.Key, Value: edit.Value.Bind(Conversions.Present)))
            .Filter(edit => held.Find(edit.Key) != edit.Value)
            .Strict();

    // --- [ACCESS]

    private static IO<T> Hosted<T>(TextOwner owner, IO<T> work) => owner is File3dm or File3dmNamedSnapshot ? work : work.OnMainThread;

    private static Fin<Entries> Opened(TextOwner owner, Option<KeyName> section) {
        return owner switch {
            RhinoDoc doc => Strings(doc.Strings.Count, doc.Strings.GetKey, doc.Strings.GetValue, doc.Strings.GetValue,
                doc.Strings.GetEntryNames, doc.Strings.GetValue, doc.Strings.SetString, doc.Strings.SetString, doc.Strings.Delete, doc.Strings.Delete),
            File3dm file => Strings(file.Strings.Count, file.Strings.GetKey, file.Strings.GetValue, file.Strings.GetValue,
                file.Strings.GetEntryNames, file.Strings.GetValue, file.Strings.SetString, file.Strings.SetString, file.Strings.Delete, file.Strings.Delete),
            RhinoObject held => (held is not GripObject && held.Document is { } doc
                    ? Optional(doc.Objects.FindId(held.Id)).Map(static live => live.Attributes)
                    : Optional(held.Attributes))
                .ToFin(Fault.Of(RhinoReason.Missing, held.Id))
                .Bind(attributes => Bag(attributes.GetUserString, attributes.GetUserStrings, changes => ObjectEdits.Attributes(
                    held.Document, new ObjectTarget.Ids([held.Id]), _ => [Staged<ObjectAttributes>(
                        toHashMap<EqStringOrdinalIgnoreCase, string, Option<string>>(changes), static staged => staged)], Some(ObjectModes.Ignored)).Map(unit))),
            RhinoViewport held => Bag(held.GetUserString, held.GetUserStrings, changes => Calls.Accepted(() =>
                held.SetUserStrings(changes.Map(static edit => KeyValuePair.Create(edit.Key, edit.Value.ValueUnsafe())), replace: false))),
            ObjectAttributes held => Row(held.GetUserString, held.GetUserStrings, held.SetUserString),
            GeometryBase held => Row(held.GetUserString, held.GetUserStrings, held.SetUserString),
            Layer held => Row(held.GetUserString, held.GetUserStrings, held.SetUserString),
            Group held => Row(held.GetUserString, held.GetUserStrings, held.SetUserString),
            PageViewGroup held => Row(held.GetUserString, held.GetUserStrings, held.SetUserString),
            DimensionStyle held => Row(held.GetUserString, held.GetUserStrings, held.SetUserString),
            HatchPattern held => Row(held.GetUserString, held.GetUserStrings, held.SetUserString),
            Linetype held => Row(held.GetUserString, held.GetUserStrings, held.SetUserString),
            Material held => Row(held.GetUserString, held.GetUserStrings, held.SetUserString),
            InstanceDefinitionGeometry held => Row(held.GetUserString, held.GetUserStrings, held.SetUserString),
            File3dmNamedSnapshot held => Row(held.GetUserString, held.GetUserStrings, held.SetUserString),
            SnapshotText held => Fault.Unless(held.Table.Contains(held.Name), RhinoReason.Missing, held.Name).Bind(_ => Bag(
                key => held.Table.GetUserString(held.Name, key), () => held.Table.GetUserStrings(held.Name), changes => Snapshots.Edit(held.Table.Document, held.Name,
                    new SnapshotEdit.Texts(toHashMap<EqStringOrdinalIgnoreCase, string, Option<string>>(changes))))),
        };

        Fin<Entries> Bag(Func<string, string?> get, Func<NameValueCollection> read, Func<Seq<(string Key, Option<string> Value)>, IO<Unit>> write)
            => Fault.Unless(section.IsNone, RhinoReason.Unsupported, (Owner: owner, Section: section))
                .Map(_ => new Entries(key => Conversions.Present(get(key)), () => Of(read()), write));

        Fin<Entries> Row(Func<string, string?> get, Func<NameValueCollection> read, Func<string, string?, bool> set)
            => Bag(get, read, changes => IO.lift(() => Calls.Each(changes, (edit, index) =>
                Fault.Unless(set(edit.Key, edit.Value.ValueUnsafe()), RhinoReason.Declined, edit.Key, index)).Map(static _ => unit)));

        Entries Strings(
            int count, Func<int, string> key, Func<int, string> value, Func<string, string?> rootValue,
            Func<string, string[]?> entryNames, Func<string, string, string?> sectionValue,
            Func<string, string, string> setRoot, Func<string, string, string, string> setSection,
            Action<string> deleteRoot, Action<string, string> deleteSection)
            => section.Match(
                Some: name => new Entries(
                    entry => Qualified(entry).Map(_ => Conversions.Present(sectionValue(name, entry))),
                    () => toHashMap<EqStringOrdinalIgnoreCase, string, string>(
                        Conversions.Rows(entryNames(name)).Choose(entry => Conversions.Present(sectionValue(name, entry)).Map(found => (entry, found)))),
                    changes => Written(changes, (entry, text) => ignore(setSection(name, entry, text)), entry => fun(deleteSection)(name, entry))),
                None: () => new Entries(
                    entry => Qualified(entry).Map(_ => Conversions.Present(rootValue(entry))),
                    () => toHashMap<EqStringOrdinalIgnoreCase, string, string>(
                        toSeq(Enumerable.Range(0, count)).Choose(index => key(index) is var full && !full.Contains(KeyName.Separator, StringComparison.Ordinal)
                            ? Conversions.Present(value(index)).Map(found => (full, found))
                            : None)),
                    changes => Written(changes, (entry, text) => ignore(setRoot(entry, text)), fun(deleteRoot))));

        static Fin<Unit> Qualified(string key) => Fault.Unless(KeyName.Qualified(key), RhinoReason.Unqualified, key);

        static IO<Unit> Written(Seq<(string Key, Option<string> Value)> changes, Func<string, string, Unit> set, Func<string, Unit> delete)
            => IO.lift(() => changes.Traverse(static edit => Qualified(edit.Key)).As()
                .Map(_ => changes.Iter(edit => edit.Value.Match(Some: text => set(edit.Key, text), None: () => delete(edit.Key)))));
    }
}

public static class HostObservations {
    extension<T>(HostEvent<T> source) {
        public IO<IO<Unit>> Observe(Action<T> receive)
            => IO.env.Bind(caller => IO.lift(() => EnvIO.New(token: CancellationToken.None, syncContext: caller.SyncContext))
                .Transferring(scope => source.Subscribe(receive).Scoped(Some(scope)).OnMainThread.Map(_ => Released(scope)), Released));
    }

    private static IO<Unit> Released(EnvIO scope) => IO.lift(scope.Dispose).OnMainThread.Uninterrupted;
}
