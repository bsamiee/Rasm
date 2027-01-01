using System.Buffers;
using System.Collections.Generic;
using System.Collections.Specialized;
using System.Text;
using System.Text.Json;
using LanguageExt.ClassInstances;
using NodaTime;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Events;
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

    internal static string Path(Option<KeyName> section, string entry) => section.Map(name => $"{name}{Separator}{entry}").IfNone(entry);
}

public readonly union TextOwner(
    RhinoDoc, File3dm, RhinoObject, ObjectAttributes, GeometryBase, RhinoViewport, ModelComponent, File3dmNamedSnapshot, (SnapshotTable Table, string Snapshot));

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
            | (owner is RhinoDoc or RhinoObject ? StoreCapabilities.Watch : StoreCapabilities.None);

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
               return RhinoJson.StoredValue(parsed.RootElement.GetRawText());
           }).Run().MapFail(error => Fault.Of(StorageReason.Unreadable, (owner, collection, key), inner: error))
           select Execution.Direct(
               from time in Now
               from saved in Access(Written(place.Section, place.Entry, Some(Enveloped(time, version, payload.Value.Bytes.Span))))
               select payload.Revision);

    protected override Fin<Execution<bool>> DeleteDocument(string collection, string key, Option<Precondition> when) => RemoveValue(collection, key, when);

    protected override Fin<Execution<Seq<Stored<Unit>>>> ListDocuments(string collection, Page page)
        => ListDocumentValues(collection, page).Map(static plan => plan.Map(static rows => rows.Map(static row =>
            new Stored<Unit>(row.Key, unit, row.Revision, row.UpdatedAt, row.ByteCount, row.SchemaVersion)).Strict()));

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
            (EncodedBytes content, Revision revision) = RhinoJson.StoredValue(root.GetProperty(ContentProperty).GetRawText());
            return new Stored<EncodedBytes>(key, content, revision, Instant.FromUnixTimeTicks(root.GetProperty(TimeProperty).GetInt64()), content.Bytes.Length,
                root.TryGetProperty(SchemaProperty, out JsonElement schema) ? Some(schema.GetInt32()) : None);
        }).Run().MapFail(error => Fault.Of(StorageReason.Unreadable, (owner, key), inner: error));

    // --- [VALUES]

    protected override Fin<Execution<Option<(EncodedBytes Value, Revision Revision)>>> GetValue(string keyspace, string key)
        => Placed(keyspace, key, hasKey: true).Map(place => Execution.Direct(Access(UserText.Get(owner, place.Entry, place.Section))
            .Map(static found => found.Map(RhinoJson.StoredValue))));

    protected override Fin<Execution<Revision>> SetValue(string keyspace, string key, EncodedBytes value, Option<Precondition> when, Option<NodaTime.Duration> expiry)
        => from supported in Fault.Unless(when.IsNone && expiry.IsNone && value.Kind == CodecKind.Json,
               StorageReason.Unsupported, (owner, keyspace, key, when, expiry, value.Kind))
           from place in Placed(keyspace, key, hasKey: true)
           from text in value.StorageText(value.Bytes.Length)
           from valid in Fault.Unless(text.Length > 0 && !text.Contains('\0', StringComparison.Ordinal), StorageReason.Unreadable, value.Bytes.Length)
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
            string root = KeyName.Path(place.Section, place.Entry);
            Fin<IO<HostEvent<Seq<(string Key, ChangeKind Kind)>>>> changes = owner switch {
                RhinoDoc doc => IO.lift<HostEvent<Seq<(string Key, ChangeKind Kind)>>>(() => DocumentEvents.UserTextChanged.In(doc).Choose(args =>
                    args.Key is not { Length: > 0 } ? Some(Seq(("", ChangeKind.Invalidated)))
                    : args.Key.StartsWith(root, StringComparison.OrdinalIgnoreCase)
                        ? Some(Seq((args.Key[root.Length..], Kind(Conversions.Present(args.Document.Strings.GetValue(args.Key)).IsSome))))
                        : None)),
                RhinoObject held => IO.lift(() => ObjectChanges(held, root)),
                File3dm or ObjectAttributes or GeometryBase or RhinoViewport or ModelComponent or File3dmNamedSnapshot or ValueTuple<SnapshotTable, string>
                    => Fault.Of(StorageReason.Unsupported, (owner, Channel: channel)),
            };

            return changes.Map(source => Execution.Direct(WatchSubscription.FromEvents<(string Key, ChangeKind Kind)>(
                channel, prefix, deliver => source.OnMainThread
                    .Bind(raised => raised.Subscribe(rows => rows.Iter(row => deliver(Some(row)))).Map(static _ => unitIO)),
                row => Now.Map(at => row.Match(
                    Some: held => new ChangeNotice(channel, held.Key, held.Kind, None, at),
                    None: () => new ChangeNotice(channel, "", ChangeKind.Invalidated, None, at))),
                comparison: StringComparison.OrdinalIgnoreCase)));
        });

    private static HostEvent<Seq<(string Key, ChangeKind Kind)>> ObjectChanges(RhinoObject owner, string root) {
        RhinoDoc doc = owner.Document;
        Guid id = owner.Id;
        return DocumentEvents.AttributesChanged.In(doc).Choose(args => args.RhinoObject.Id == id
                ? Optional(args.OldAttributes).Map(before => Diff(before, args.NewAttributes))
                : None)
            + DocumentEvents.ObjectChanges(doc)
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

    private static IO<T> Hosted<T>(TextOwner owner, IO<T> work) => owner is File3dm or File3dmNamedSnapshot ? work : work.OnMainThread;

    private static Fin<Entries> Opened(TextOwner owner, Option<KeyName> section) {
        return owner switch {
            RhinoDoc { Strings: var table } => Strings(() => table.Count, table.GetKey, table.GetValue, table.GetValue, table.SetString, table.Delete),
            File3dm { Strings: var table } => Strings(() => table.Count, table.GetKey, table.GetValue, table.GetValue, table.SetString, table.Delete),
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
            ModelComponent held => Component(held),
            File3dmNamedSnapshot held => Row(held.GetUserString, held.GetUserStrings, held.SetUserString),
            ValueTuple<SnapshotTable, string>(var table, var name) => Fault.Unless(table.Contains(name), RhinoReason.Missing, name).Bind(_ => Bag(
                key => table.GetUserString(name, key), () => table.GetUserStrings(name),
                changes => Commits.Write(table.Document, changes.IterM(edit => EditTransaction.Recorded(
                    IO.lift(() => Conversions.Present(table.GetUserString(name, edit.Key))), Texted(table, name, edit.Key, edit.Value), (prior, _) => Texted(table, name, edit.Key, prior)))))),
        };

        static IO<Unit> Texted(SnapshotTable table, string name, string key, Option<string> text) => Calls.Accepted(() => table.SetUserString(name, key, text.ValueUnsafe()));

        Fin<Entries> Component(ModelComponent held)
            => Row(held._GetUserString, held._GetUserStrings, held switch {
                Layer layer => layer.SetUserString,
                Group group => group.SetUserString,
                PageViewGroup pages => pages.SetUserString,
                _ => held._SetUserString,
            });

        Fin<Entries> Bag(Func<string, string?> get, Func<NameValueCollection> read, Func<Seq<(string Key, Option<string> Value)>, IO<Unit>> write)
            => Fault.Unless(section.IsNone, RhinoReason.Unsupported, (Owner: owner, Section: section))
                .Map(_ => new Entries(key => Conversions.Present(get(key)), () => Of(read()), write));

        Fin<Entries> Row(Func<string, string?> get, Func<NameValueCollection> read, Func<string, string?, bool> set)
            => Bag(get, read, changes => IO.lift(() => Calls.Each(changes, (edit, index) =>
                Fault.Unless(set(edit.Key, edit.Value.ValueUnsafe()), RhinoReason.Declined, edit.Key, index)).Map(static _ => unit)));

        Entries Strings(Func<int> count, Func<int, string> key, Func<int, string> value, Func<string, string?> get, Func<string, string, string> set, Action<string> delete) {
            string prefix = KeyName.Path(section, "");
            return new(
                entry => Fault.Unless(KeyName.Qualified(entry), RhinoReason.Unqualified, entry).Map(_ => Conversions.Present(get(prefix + entry))),
                () => toHashMap<EqStringOrdinalIgnoreCase, string, string>(toSeq(Enumerable.Range(0, count())).Choose(index => {
                    string full = key(index);
                    return full.Length > prefix.Length && (section.IsSome
                        ? full.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)
                        : !full.Contains(KeyName.Separator, StringComparison.Ordinal))
                        ? Conversions.Present(value(index)).Map(found => (full[prefix.Length..], found))
                        : None;
                })),
                changes => IO.lift(() => changes.Iter(edit => {
                    string path = prefix + edit.Key;
                    edit.Value.Match(Some: text => { _ = set(path, text); }, None: () => delete(path));
                })));
        }
    }

    // --- [MAPS]

    public static HashMap<EqStringOrdinalIgnoreCase, string, string> Of(NameValueCollection bag)
        => toHashMap<EqStringOrdinalIgnoreCase, string, string>(Conversions.Rows(bag.AllKeys).Choose(key => Conversions.Present(bag[key]).Map(value => (key, value))));

    public static HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> Replacing(
        HashMap<EqStringOrdinalIgnoreCase, string, string> held, HashMap<EqStringOrdinalIgnoreCase, string, string> desired)
        => held.Map(static _ => Option<string>.None).Union(desired.Map(static value => Some(value)), static (_, _, value) => value);

    // --- [READS]

    public static IO<Seq<KeyName>> Sections(TextOwner owner)
        => Hosted(owner, IO.lift(() => owner switch {
            RhinoDoc doc => Conversions.Rows(doc.Strings.GetSectionNames()).Traverse(KeyName.Validated).As(),
            File3dm file => Conversions.Rows(file.Strings.GetSectionNames()).Traverse(KeyName.Validated).As(),
            RhinoObject or ObjectAttributes or GeometryBase or RhinoViewport or ModelComponent or File3dmNamedSnapshot or ValueTuple<SnapshotTable, string>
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
            Holds = target => Opened(owner(target), None).Bind(entries => Changed(entries, edits)).Exists(static changes => changes.IsEmpty),
        };

    internal static IO<bool> Apply(TextOwner owner, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits, Option<KeyName> section)
        => Hosted(owner,
            from entries in IO.lift(() => Opened(owner, section))
            from changes in IO.lift(() => Changed(entries, edits))
            let write = entries.Write(changes.Map(static edit => (edit.Key, edit.After)).Strict())
            from written in unless(changes.IsEmpty, owner is RhinoDoc
                ? EditTransaction.Recorded(write, _ => entries.Write(changes.Map(static edit => (edit.Key, edit.Before)).Strict()))
                : write).As()
            select !changes.IsEmpty);

    private static Fin<Seq<(string Key, Option<string> Before, Option<string> After)>> Changed(Entries entries, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits)
        => edits.ToSeq().Traverse(edit => entries.Get(edit.Key).Map(before => (edit.Key, Before: before, After: edit.Value.Bind(Conversions.Present)))).As()
            .Map(static rows => rows.Filter(static edit => edit.Before != edit.After).Strict());
}
