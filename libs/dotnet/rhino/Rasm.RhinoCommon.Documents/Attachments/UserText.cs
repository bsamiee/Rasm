using System.Collections.Generic;
using System.Collections.Specialized;
using System.Text;
using LanguageExt.ClassInstances;
using NodaTime;
using Rasm.RhinoCommon.Documents.Annotation.Styles;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Storage.Serialization;
using Rasm.Storage.Watching;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Attachments;

// --- [MODELS] --------------------------------------------------------------------------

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

public sealed record SnapshotText(SnapshotTable Table, SnapshotName Name);

public readonly union TextOwner(
    RhinoDoc, File3dm, RhinoObject, ObjectAttributes, GeometryBase, RhinoViewport, Layer, Group, PageViewGroup, DimensionStyle, HatchPattern, Linetype, Material,
    InstanceDefinitionGeometry, File3dmNamedSnapshot, SnapshotText);

// --- [SERVICES] ------------------------------------------------------------------------

internal class UserTextInterpreter(IO<Instant> now, TextOwner owner, Option<KeyName> section) : StoreInterpreter(now) {
    private const char Joint = '.';

    // --- [LIFECYCLE]

    protected override StoreCapabilities Capabilities
        => StoreCapabilities.Values | (owner is RhinoDoc or RhinoObject ? StoreCapabilities.Watch | StoreCapabilities.ReadyWatch : StoreCapabilities.None);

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
        => Placed(keyspace, "").Map(place => Execution.Direct(Access(UserText.Read(owner, place.Section))
            .Map(held => page.Over(
                held.Keys.Where(entry => entry.StartsWith(place.Entry, StringComparison.OrdinalIgnoreCase))
                    .Select(entry => entry[place.Entry.Length..]),
                identity,
                StringComparison.OrdinalIgnoreCase))));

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
            + (DocumentEvents.ObjectAdded.WithHeadless().In(doc) + DocumentEvents.ObjectDeleted.WithHeadless().In(doc)
                + DocumentEvents.ObjectUndeleted.WithHeadless().In(doc))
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

    // --- [WRITES]

    protected virtual IO<T> Access<T>(IO<T> work) => work;

    protected virtual IO<bool> Written(Option<KeyName> place, string key, Option<string> value)
        => UserText.Apply(owner, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>>((key, value)), place);

    // --- [PLACES]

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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class UserText {
    private static readonly UTF8Encoding s_utf8 = new(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: true);

    internal static Fin<string> StorageText(ReadOnlyMemory<byte> bytes)
        => Try.lift(() => s_utf8.GetString(bytes.Span)).Run()
            .MapFail(error => Fault.Of(StorageReason.Unreadable, bytes.Length, inner: error))
            .Bind(text => text.Length > 0 && !text.Contains('\0', StringComparison.Ordinal)
                ? Fin.Succ(text)
                : Fault.Of(StorageReason.Unreadable, bytes.Length));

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
            RhinoObject or ObjectAttributes or GeometryBase or RhinoViewport or Layer or Group or PageViewGroup or DimensionStyle or HatchPattern or Linetype or Material
                or InstanceDefinitionGeometry or File3dmNamedSnapshot or SnapshotText
                => Fault.Of(RhinoReason.Unsupported, (Owner: owner, Sections: true)),
        }));

    public static IO<Option<string>> Get(TextOwner owner, string key, Option<KeyName> section = default)
        => Hosted(owner, IO.lift(() => {
            Fin<Option<string>> TableGet(Func<string, string?> root, Func<string, string, string?> scoped)
                => Fault.Unless(KeyName.Qualified(key), RhinoReason.Unqualified, key)
                    .Map(_ => Conversions.Present(section.Match(Some: name => scoped(name, key), None: () => root(key))));

            Fin<Option<string>> EntryGet(Func<string, string?> read)
                => Fault.Unless(section.IsNone, RhinoReason.Unsupported, (Owner: owner, Section: section))
                    .Map(_ => Conversions.Present(read(key)));

            return owner switch {
                RhinoDoc doc => TableGet(doc.Strings.GetValue, doc.Strings.GetValue),
                File3dm file => TableGet(file.Strings.GetValue, file.Strings.GetValue),
                RhinoObject held => ObjectAttributesOf(held).Traverse(attributes => EntryGet(attributes.GetUserString)).As().Map(static found => found.Flatten()),
                ObjectAttributes held => EntryGet(held.GetUserString),
                GeometryBase held => EntryGet(held.GetUserString),
                RhinoViewport held => EntryGet(held.GetUserString),
                Layer held => EntryGet(held.GetUserString),
                Group held => EntryGet(held.GetUserString),
                PageViewGroup held => EntryGet(held.GetUserString),
                DimensionStyle held => EntryGet(held.GetUserString),
                HatchPattern held => EntryGet(held.GetUserString),
                Linetype held => EntryGet(held.GetUserString),
                Material held => EntryGet(held.GetUserString),
                InstanceDefinitionGeometry held => EntryGet(held.GetUserString),
                File3dmNamedSnapshot held => EntryGet(held.GetUserString),
                SnapshotText held => Fault.Unless(section.IsNone, RhinoReason.Unsupported, (Owner: owner, Section: section))
                    .Bind(_ => Present(held))
                    .Map(_ => Conversions.Present(held.Table.GetUserString(held.Name, key))),
            };
        }));

    public static IO<HashMap<EqStringOrdinalIgnoreCase, string, string>> Read(TextOwner owner, Option<KeyName> section = default)
        => Hosted(owner, IO.lift(() => owner is RhinoObject held && section.IsNone
            ? ObjectAttributesOf(held).Map(static attributes => Of(attributes.GetUserStrings())).IfNone([])
            : Access(owner, section, static (values, _) => values)));

    // --- [WRITES]

    public static IO<Unit> Write(TextOwner owner, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits, Option<KeyName> section = default) => Apply(owner, edits, section).Map(unit);

    public static IO<Unit> Write(RhinoDoc doc, ComponentRef<Layer> address, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits)
        => WriteTable(doc, Layers.Table, address, edits, static held => held);

    public static IO<Unit> Write(RhinoDoc doc, ComponentRef<PageViewGroup> address, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits)
        => WriteTable(doc, PageViewGroups.Table, address, edits, static held => held);

    public static IO<Unit> Write(RhinoDoc doc, ComponentRef<DimensionStyle> address, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits)
        => WriteTable(doc, DimensionStyles.Table, address, edits, static held => held);

    public static IO<Unit> Write(RhinoDoc doc, ComponentRef<HatchPattern> address, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits)
        => WriteTable(doc, HatchPatterns.Table, address, edits, static held => held);

    public static IO<Unit> Write(RhinoDoc doc, ComponentRef<Linetype> address, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits)
        => WriteTable(doc, Linetypes.Table, address, edits, static held => held);

    public static IO<Unit> Write(RhinoDoc doc, ComponentRef<Group> address, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits)
        => Groups.Find(doc, address).Bind(group => Apply(group, edits, None).Map(unit)).OnMainThread;

    private static IO<Unit> WriteTable<T>(RhinoDoc doc, Table<T> table, ComponentRef<T> address,
        HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits, Func<T, TextOwner> owner) where T : ModelComponent
        => table.Put(doc, Some(address), [Staged(edits, owner)]).Map(unit);

    public static IO<Unit> Write(RhinoDoc doc, ComponentRef<Material> address, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits)
        => WriteComponent(
            IO.lift(() => (address switch {
                ComponentRef<Material>.ById { Id: var id } => Conversions.Present(doc.Materials.Find(id, ignoreDeletedMaterials: true)).Bind(index => Optional(doc.Materials.FindIndex(index))),
                ComponentRef<Material>.ByIndex { Index: var index } => Optional(doc.Materials.FindIndex(index)),
                ComponentRef<Material>.ByName { Name: var name } => Conversions.Present(doc.Materials.Find(name, ignoreDeletedMaterials: true)).Bind(index => Optional(doc.Materials.FindIndex(index))),
            }).Filter(static row => !row.IsDeleted).ToFin(Fault.Of(RhinoReason.Missing, address))).OnMainThread,
            static live => {
                Material staged = new();
                staged.CopyFrom(live);
                return staged;
            },
            static row => row,
            (live, staged) => doc.Materials.Modify(staged, live.Index, quiet: true),
            edits);

    public static IO<Unit> Write(RhinoDoc doc, ComponentRef<InstanceDefinition> address, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits)
        => (from definition in IO.lift(Fin<InstanceDefinition> () => {
            InstanceDefinition? candidate = address switch {
                ComponentRef<InstanceDefinition>.ById byId => doc.InstanceDefinitions.Find(byId.Id, ignoreDeletedInstanceDefinitions: true),
                ComponentRef<InstanceDefinition>.ByIndex byIndex => byIndex.Index >= 0 && byIndex.Index < doc.InstanceDefinitions.Count ? doc.InstanceDefinitions[byIndex.Index] : null,
                ComponentRef<InstanceDefinition>.ByName byName => doc.InstanceDefinitions.Find(byName.Name),
            };
            return Optional(candidate).Filter(static row => !row.IsDeleted).ToFin(Fault.Of(RhinoReason.Missing, address));
        })
            from applied in Apply(definition, edits, None)
            select unit).OnMainThread;

    public static Step<T> Staged<T>(HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits, Func<T, TextOwner> owner) where T : class
        => new(target => Apply(owner(target), edits, None).Map(_ => target), edits) {
            Holds = Some<Func<T, bool>>(target => Access(owner(target), None, (held, _) => Changed(held, edits).IsEmpty).Exists(static same => same)),
        };

    internal static IO<bool> Apply(TextOwner owner, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits, Option<KeyName> section)
        => Hosted(owner, IO.lift(() => Access(owner, section, (held, write) => Changed(held, edits) switch {
            { IsEmpty: true } => IO.pure(value: false),
            var changes => write(changes).Map(static _ => true),
        })).Flatten());

    private static IO<Unit> WriteComponent<T>(
        IO<T> find, Func<T, T> copy, Func<T, TextOwner> owner, Func<T, T, bool> commit,
        HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits) where T : ModelComponent
        => (from live in find
            from staged in use(() => copy(live))
            from changed in Apply(owner(staged), edits, None)
            from saved in when(changed, IO.lift(() => Fault.Unless(commit(live, staged), RhinoReason.Declined, live.Id))).As()
            select unit).Bracket().OnMainThread;

    private static Seq<(string Key, Option<string> Value)> Changed(
        HashMap<EqStringOrdinalIgnoreCase, string, string> held, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits)
        => toSeq<(string Key, Option<string> Value)>(edits)
            .Map(static edit => (edit.Key, Value: edit.Value.Bind(Conversions.Present)))
            .Filter(edit => held.Find(edit.Key) != edit.Value)
            .Strict();

    // --- [HOSTS]

    private static Option<ObjectAttributes> ObjectAttributesOf(RhinoObject owner)
        => owner is not GripObject && owner.Document is { } doc
            ? Optional(doc.Objects.FindId(owner.Id)).Map(static live => live.Attributes)
            : Optional(owner.Attributes);

    private static Fin<Unit> Present(SnapshotText target) => Fault.Unless(target.Table.Contains(target.Name), RhinoReason.Missing, target.Name);

    private static IO<T> Hosted<T>(TextOwner owner, IO<T> work) => owner is File3dm or File3dmNamedSnapshot ? work : work.OnMainThread;

    private static Fin<T> Access<T>(TextOwner owner, Option<KeyName> section,
        Func<HashMap<EqStringOrdinalIgnoreCase, string, string>, Func<Seq<(string Key, Option<string> Value)>, IO<Unit>>, T> use) {
        T Table(
            int count, Func<int, string> key, Func<int, string> value,
            Func<string, string[]?> entryNames, Func<string, string, string?> sectionValue,
            Func<string, string, string> setRoot, Func<string, string, string, string> setSection,
            Action<string> deleteRoot, Action<string, string> deleteSection) {
            HashMap<EqStringOrdinalIgnoreCase, string, string> entries = section.Match(
                Some: name => toHashMap<EqStringOrdinalIgnoreCase, string, string>(
                    Conversions.Rows(entryNames(name)).Choose(entry => Conversions.Present(sectionValue(name, entry)).Map(found => (entry, found)))),
                None: () => toHashMap<EqStringOrdinalIgnoreCase, string, string>(
                    toSeq(Enumerable.Range(0, count)).Choose(index => key(index) is var full && !full.Contains(KeyName.Separator, StringComparison.Ordinal)
                        ? Conversions.Present(value(index)).Map(found => (full, found))
                        : None)));

            IO<Unit> Write(Seq<(string Key, Option<string> Value)> changes)
                => IO.lift(() => changes.Traverse(static edit => Fault.Unless(
                        KeyName.Qualified(edit.Key), RhinoReason.Unqualified, edit.Key))
                    .As()
                    .Map(_ => changes.Fold(unit, (_, edit) => section.Match(
                        Some: name => edit.Value.Match(Some: text => ignore(setSection(name, edit.Key, text)), None: () => fun(deleteSection)(name, edit.Key)),
                        None: () => edit.Value.Match(Some: text => ignore(setRoot(edit.Key, text)), None: () => fun(deleteRoot)(edit.Key))))));

            return use(entries, Write);
        }

        Fin<T> Bag(Func<NameValueCollection> read, Func<Seq<(string Key, Option<string> Value)>, IO<Unit>> write)
            => Fault.Unless(section.IsNone, RhinoReason.Unsupported, (Owner: owner, Section: section)).Map(_ => use(Of(read()), write));

        Fin<T> Instance(Func<NameValueCollection> read, Func<string, string?, bool> set)
            => Bag(read, changes => IO.lift(() => Calls.Each(changes, (edit, index) =>
                Fault.Unless(set(edit.Key, edit.Value.ValueUnsafe()), RhinoReason.Declined, edit.Key, index)).Map(static _ => unit)));

        return owner switch {
            RhinoDoc doc => Table(doc.Strings.Count, doc.Strings.GetKey, doc.Strings.GetValue,
                doc.Strings.GetEntryNames, doc.Strings.GetValue, doc.Strings.SetString, doc.Strings.SetString, doc.Strings.Delete, doc.Strings.Delete),
            File3dm file => Table(file.Strings.Count, file.Strings.GetKey, file.Strings.GetValue,
                file.Strings.GetEntryNames, file.Strings.GetValue, file.Strings.SetString, file.Strings.SetString, file.Strings.Delete, file.Strings.Delete),
            RhinoObject held => ObjectAttributesOf(held).ToFin(Fault.Of(RhinoReason.Missing, held.Id))
                .Bind(attributes => Bag(attributes.GetUserStrings, changes => ObjectEdits.Attributes(
                held.Document, new ObjectTarget.Ids([held.Id]), _ => [Staged<ObjectAttributes>(
                    toHashMap<EqStringOrdinalIgnoreCase, string, Option<string>>(changes), static staged => staged)], Some(ObjectModes.Ignored)).Map(unit))),
            RhinoViewport held => Bag(held.GetUserStrings, changes => Calls.Accepted(() =>
                held.SetUserStrings(changes.Map(static edit => KeyValuePair.Create(edit.Key, edit.Value.ValueUnsafe())), replace: false))),
            ObjectAttributes held => Instance(held.GetUserStrings, held.SetUserString),
            GeometryBase held => Instance(held.GetUserStrings, held.SetUserString),
            Layer held => Instance(held.GetUserStrings, held.SetUserString),
            Group held => Instance(held.GetUserStrings, held.SetUserString),
            PageViewGroup held => Instance(held.GetUserStrings, held.SetUserString),
            DimensionStyle held => Instance(held.GetUserStrings, held.SetUserString),
            HatchPattern held => Instance(held.GetUserStrings, held.SetUserString),
            Linetype held => Instance(held.GetUserStrings, held.SetUserString),
            Material held => Instance(held.GetUserStrings, held.SetUserString),
            InstanceDefinitionGeometry held => Instance(held.GetUserStrings, held.SetUserString),
            File3dmNamedSnapshot held => Instance(held.GetUserStrings, held.SetUserString),
            SnapshotText held => Present(held).Bind(_ => Bag(() => held.Table.GetUserStrings(held.Name), changes =>
                Snapshots.Edit(held.Table.Document, held.Name,
                    new SnapshotEdit.Texts(toHashMap<EqStringOrdinalIgnoreCase, string, Option<string>>(changes))))),
        };
    }
}

public static class HostObservations {
    extension<T>(HostEvent<T> source) {
        public IO<IO<Unit>> Observe(Action<T> receive)
            => IO.env.Bind(caller => IO.lift(() => EnvIO.New(token: CancellationToken.None, syncContext: caller.SyncContext))
                .Transferring(scope => source.Subscribe(receive).Scoped(Some(scope)).OnMainThread.Map(_ => Release(scope)),
                    static scope => Release(scope)));
    }

    private static IO<Unit> Release(EnvIO scope) => IO.lift(scope.Dispose).OnMainThread.Uninterrupted;
}
