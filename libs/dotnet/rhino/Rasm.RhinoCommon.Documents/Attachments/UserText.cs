using System.Collections.Generic;
using System.Collections.Specialized;
using System.Text;
using LanguageExt.ClassInstances;
using NodaTime;
using Rasm.Data;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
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
        => validationError = value.Length > 0 && !value.Contains(Separator, StringComparison.Ordinal) ? null : Fault.Of(RhinoReason.Unqualified, value);
}

public readonly union TextOwner(
    RhinoDoc, File3dm, RhinoObject, ObjectAttributes, GeometryBase, RhinoViewport, Layer, Group, PageViewGroup, DimensionStyle, HatchPattern, Linetype, Material,
    InstanceDefinitionGeometry, File3dmNamedSnapshot);

// --- [SERVICES] ------------------------------------------------------------------------

internal class UserTextInterpreter(IO<Instant> now, TextOwner owner, Option<KeyName> section) : StoreInterpreter(now) {
    private const char Joint = '.';

    // --- [LIFECYCLE]

    protected override StoreCapabilities Capabilities
        => StoreCapabilities.Values | (owner is RhinoDoc or RhinoObject ? StoreCapabilities.Watch | StoreCapabilities.ReadyWatch : StoreCapabilities.None);

    // --- [VALUES]

    protected override Fin<IO<IO<Option<(EncodedBytes Value, Revision Revision)>>>> GetValue(string keyspace, string key)
        => Placed(keyspace, key).Map(place => UserText.Read(owner, place.Section)
            .Map(held => IO.pure(held.Find(place.Entry)
                .Map(static text => new EncodedBytes(CodecKind.Json, Encoding.UTF8.GetBytes(text)))
                .Map(static content => (Value: content, Revision: content.Digest)))));

    protected override Fin<IO<IO<Revision>>> SetValue(string keyspace, string key, EncodedBytes value, Option<Precondition> when, Option<NodaTime.Duration> expiry)
        => from supported in Fault.Unless(when.IsNone && expiry.IsNone && value.Kind == CodecKind.Json,
               DataReason.Unsupported, (owner, keyspace, key, when, expiry, value.Kind))
           from place in Placed(keyspace, key)
           select Written(place.Section, place.Entry, Some(Encoding.UTF8.GetString(value.Bytes.Span))).Map(_ => IO.pure(value.Digest));

    protected override Fin<IO<IO<bool>>> RemoveValue(string keyspace, string key, Option<Precondition> when)
        => from supported in Fault.Unless(when.IsNone, DataReason.Unsupported, (owner, keyspace, key, when))
           from place in Placed(keyspace, key)
           select Written(place.Section, place.Entry, None).Map(static removed => IO.pure(removed));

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

    protected override Fin<IO<IO<WatchSubscription>>> OpenWatch(string channel, Option<string> prefix)
        => Placed(channel, "").Bind(place => {
            string root = place.Section.Map(static name => $"{name}{KeyName.Separator}").IfNone("") + place.Entry;
            Fin<HostEvent<Seq<(string Key, ChangeKind Kind)>>> changes = owner switch {
                RhinoDoc doc => DocumentEvents.UserTextChanged.In(doc)
                    .Choose(static args => Some(Seq((args.Key, Kind(Conversions.Present(args.Document.Strings.GetValue(args.Key)).IsSome))))),
                RhinoObject held => DocumentEvents.AttributesChanged.In(held.Document).Choose(args => args.RhinoObject.Id == held.Id
                    ? Some(Changed(UserText.Of(args.OldAttributes.GetUserStrings()), UserText.Of(args.NewAttributes.GetUserStrings())))
                    : None),
                File3dm or ObjectAttributes or GeometryBase or RhinoViewport or Layer or Group or PageViewGroup or DimensionStyle or HatchPattern or Linetype or Material
                    or InstanceDefinitionGeometry or File3dmNamedSnapshot
                    => Fault.Of(DataReason.Unsupported, (owner, Channel: channel)),
            };
            return changes.Map(source => WatchSubscription.FromSource(channel, prefix,
                source.OpenFeed().Map(feed => feed.Bind(rows => MonadIO.liftIO<Source, Instant>(Now).Bind(at =>
                    Source.lift(rows.Filter(row => row.Key.StartsWith(root, StringComparison.OrdinalIgnoreCase))
                        .Map(row => new ChangeNotice(channel, row.Key[root.Length..], row.Kind, None, at)))))),
                comparison: StringComparison.OrdinalIgnoreCase).Map(IO.pure));

            static Seq<(string Key, ChangeKind Kind)> Changed(HashMap<EqStringOrdinalIgnoreCase, string, string> before, HashMap<EqStringOrdinalIgnoreCase, string, string> after)
                => toSeq(Enumerable.Union(before.Keys, after.Keys, StringComparer.OrdinalIgnoreCase))
                    .Filter(key => before.Find(key) != after.Find(key))
                    .Map(key => (Key: key, Kind: Kind(after.ContainsKey(key))));
        });

    private static ChangeKind Kind(bool present) => present ? ChangeKind.Upserted : ChangeKind.Deleted;

    // --- [WRITES]

    protected virtual IO<bool> Written(Option<KeyName> place, string key, Option<string> value)
        => UserText.Apply(owner, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>>((key, value)), place);

    // --- [PLACES]

    private Fin<(Option<KeyName> Section, string Entry)> Placed(string keyspace, string key)
        => (owner is RhinoDoc or File3dm, section) switch {
            (true, { IsNone: true }) => KeyName.Validated(keyspace).Map(name => (Section: Some(name), Entry: key)),
            (false, { IsSome: true }) => Fault.Of(RhinoReason.Unsupported, (owner, section)),
            (_, var named) => Fault.Unless(!keyspace.Contains(Joint, StringComparison.Ordinal), RhinoReason.Unqualified, keyspace)
                .Map(_ => (Section: named, Entry: $"{keyspace}{Joint}{key}")),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class UserText {

    // --- [MAPS]

    public static HashMap<EqStringOrdinalIgnoreCase, string, string> Of(NameValueCollection bag)
        => toHashMap<EqStringOrdinalIgnoreCase, string, string>(Conversions.Rows(bag.AllKeys).Choose(key => Optional(bag[key]).Map(value => (key, value))));

    public static HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> Replacing(
        HashMap<EqStringOrdinalIgnoreCase, string, string> held, HashMap<EqStringOrdinalIgnoreCase, string, string> desired)
        => held.Map(static _ => Option<string>.None).Union(desired.Map(static value => Some(value)), static (_, _, value) => value);

    // --- [READS]

    public static IO<Seq<KeyName>> Sections(TextOwner owner)
        => Hosted(owner, IO.lift(() => owner switch {
            RhinoDoc doc => Conversions.Rows(doc.Strings.GetSectionNames()).Traverse(KeyName.Validated).As(),
            File3dm file => Conversions.Rows(file.Strings.GetSectionNames()).Traverse(KeyName.Validated).As(),
            RhinoObject or ObjectAttributes or GeometryBase or RhinoViewport or Layer or Group or PageViewGroup or DimensionStyle or HatchPattern or Linetype or Material
                or InstanceDefinitionGeometry or File3dmNamedSnapshot
                => Fault.Of(RhinoReason.Unsupported, (Owner: owner, Sections: true)),
        }));

    public static IO<HashMap<EqStringOrdinalIgnoreCase, string, string>> Read(TextOwner owner, Option<KeyName> section = default)
        => Hosted(owner, IO.lift(() => Access(owner, section, static (values, _) => values)));

    // --- [WRITES]

    public static IO<Unit> Write(TextOwner owner, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits, Option<KeyName> section = default) => Apply(owner, edits, section).Map(unit);

    public static Step<T> Staged<T>(HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits, Func<T, TextOwner> owner) where T : class
        => new(target => Apply(owner(target), edits, None).Map(_ => target), edits) {
            Holds = Some<Func<T, bool>>(target => Access(owner(target), None, (held, _) => Changed(held, edits).IsEmpty).Exists(static same => same)),
        };

    internal static IO<bool> Apply(TextOwner owner, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits, Option<KeyName> section)
        => Hosted(owner, IO.lift(() => Access(owner, section, (held, write) => Changed(held, edits) switch {
            { IsEmpty: true } => IO.pure(value: false),
            var changes => write(changes).Map(static _ => true),
        })).Flatten());

    private static Seq<(string Key, Option<string> Value)> Changed(
        HashMap<EqStringOrdinalIgnoreCase, string, string> held, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits)
        => toSeq<(string Key, Option<string> Value)>(edits)
            .Map(static edit => (edit.Key, Value: edit.Value.Bind(Conversions.Present)))
            .Filter(edit => held.Find(edit.Key) != edit.Value)
            .Strict();

    // --- [HOSTS]

    private static IO<T> Hosted<T>(TextOwner owner, IO<T> work) => owner is File3dm or File3dmNamedSnapshot ? work : work.OnMainThread;

    private static Fin<T> Access<T>(TextOwner owner, Option<KeyName> section,
        Func<HashMap<EqStringOrdinalIgnoreCase, string, string>, Func<Seq<(string Key, Option<string> Value)>, IO<Unit>>, T> use) {
        T Table(int count, Func<int, string> key, Func<int, string> value, Func<string, string, string> set, Action<string> delete) {
            Option<string> prefix = section.Map(static name => $"{name}{KeyName.Separator}");
            Option<string> Entry(string full)
                => prefix.Match(
                    Some: head => full.StartsWith(head, StringComparison.OrdinalIgnoreCase) ? Some(full[head.Length..]) : None,
                    None: () => full.Contains(KeyName.Separator, StringComparison.Ordinal) ? None : Some(full));
            IO<Unit> Write(Seq<(string Key, Option<string> Value)> changes)
                => IO.lift(() => changes.Traverse(edit => Fault.Unless(
                        edit.Key.Length > 0 && (section.IsSome || !edit.Key.Contains(KeyName.Separator, StringComparison.Ordinal)), RhinoReason.Unqualified, edit.Key))
                    .As()
                    .Map(_ => changes.Fold(unit, (_, edit) => {
                        string full = prefix.Map(head => head + edit.Key).IfNone(edit.Key);
                        return edit.Value.Match(Some: text => ignore(set(full, text)), None: () => fun(delete)(full));
                    })));

            return use(toHashMap<EqStringOrdinalIgnoreCase, string, string>(
                toSeq(Enumerable.Range(0, count)).Choose(index => Entry(key(index)).Map(entry => (entry, value(index))))), Write);
        }

        Fin<T> Bag(Func<NameValueCollection> read, Func<Seq<(string Key, Option<string> Value)>, IO<Unit>> write)
            => Fault.Unless(section.IsNone, RhinoReason.Unsupported, (Owner: owner, Section: section)).Map(_ => use(Of(read()), write));

        Fin<T> Instance(Func<NameValueCollection> read, Func<string, string?, bool> set)
            => Bag(read, changes => IO.lift(() => Calls.Each(changes, (edit, index) =>
                Fault.Unless(set(edit.Key, edit.Value.ValueUnsafe()), RhinoReason.Declined, edit.Key, index)).Map(static _ => unit)));

        return owner switch {
            RhinoDoc doc => Table(doc.Strings.Count, doc.Strings.GetKey, doc.Strings.GetValue, doc.Strings.SetString, doc.Strings.Delete),
            File3dm file => Table(file.Strings.Count, file.Strings.GetKey, file.Strings.GetValue, file.Strings.SetString, file.Strings.Delete),
            RhinoObject held => Bag(held.Attributes.GetUserStrings, changes => ObjectEdits.Attributes(
                held.Document, new ObjectTarget.Ids([held.Id]), _ => [Staged<ObjectAttributes>(
                    toHashMap<EqStringOrdinalIgnoreCase, string, Option<string>>(changes), static attributes => attributes)], Some(ObjectModes.Ignored)).Map(unit)),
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
        };
    }
}
