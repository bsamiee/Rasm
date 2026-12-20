using MathNet.Numerics;
using NodaTime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.Storage.Documents;
using Rasm.Storage.Files;
using Rasm.Storage.Watching;
using Rasm.Traversals;
using Rhino.UI;

namespace Rasm.RhinoCommon.Settings;

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<string>(SkipIParsable = true)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class PresetName {
    [MethodShape]
    public static Fin<PresetName> Validated(string value) => TryCreate(value, out PresetName? name, out Fault<RhinoReason>? fault) ? name : fault;

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref string value)
        => (validationError, value) = value.Trim() switch {
            var trimmed when NamePart.From(trimmed).ToOption().Exists(part => string.Equals(part.To(), trimmed, StringComparison.Ordinal))
                => (default(Fault<RhinoReason>?), trimmed),
            _ => (Fault.Of(RhinoReason.Unqualified, value), value),
        };
}

public closed record PresetTier {
    public sealed record Stock(Seq<Preset> Presets) : PresetTier;

    public sealed record Stored(StoreAddress Address, string Collection) : PresetTier {
        private DocumentSet<ValueSet> Records => new(Collection, ValueSetContext.Default.ValueSet);

        internal IO<Seq<(PresetName Name, Revision Revision)>> Names(Store store)
            => store.Run(Document.List(Collection)).Map(static rows => rows.Choose(static row =>
                PresetName.Validated(row.Key).ToOption().Map(name => (name, row.Revision))).Strict());

        internal IO<Seq<Preset>> Read(Store store) {
            DocumentSet<ValueSet> records = Records;
            IO<Seq<Preset>> listed = store.Run(records.ListValues())
                .Map(rows => rows.Choose(entry => PresetName.Validated(entry.Key).ToOption().Map(name => ReadEntry(name, entry))).Strict());
            return listed | @catch(static error => !error.IsCancellation, _ => Names(store).Bind(names => names.MapM(row =>
                store.Run(records.Read(row.Name)).Map(entry => ReadEntry(row.Name, entry, row.Revision))
                    | @catch(static error => !error.IsCancellation, error => IO.pure(At(row.Name, error, row.Revision))))));

            Preset ReadEntry(PresetName name, DocumentEntry<ValueSet> entry, Option<Revision> prior = default)
                => entry switch {
                    DocumentEntry<ValueSet>.Decoded { Stored: var item } => At(name, item.Value, item.Revision),
                    DocumentEntry<ValueSet>.Corrupt broken => At(name, broken.Error, broken.Metadata.Revision),
                    DocumentEntry<ValueSet>.Newer newer => At(name, Fault.Of(RhinoReason.Unreadable, (name, newer.Raw.SchemaVersion)), newer.Raw.Revision),
                    DocumentEntry<ValueSet>.Older older => At(name, Fault.Of(RhinoReason.Unreadable, (name, older.Raw.SchemaVersion)), older.Raw.Revision),
                    DocumentEntry<ValueSet>.Missing => At(name, Fault.Of(RhinoReason.Missing, name), prior),
                };
        }

        private Preset At(PresetName name, Fin<ValueSet> values, Option<Revision> revision) => new(name, values) { Tier = Some(this), Revision = revision };

        internal IO<Preset> Put(Store store, PresetName name, ValueSet values, Precondition condition)
            => store.Run(Records.Put(name, values, condition))
                .Map(revision => At(name, values, revision))
                .MapFail(error => StorageReason.Taken.IsCauseOf(error) ? Fault.Of(RhinoReason.Taken, name, inner: error) : error);

        internal IO<Unit> Remove(Store store, Preset preset)
            => store.Run(Document.Delete(Collection, preset.Name, Some(preset.Condition)))
                .Bind(removed => IO.lift(Fault.Unless(removed, RhinoReason.Missing, preset.Name)));

        internal IO<Preset> Move(Store store, Preset source, Func<Store, IO<Preset>> place) {
            Operation<Preset> transaction = Operation.Transaction(scoped => place(scoped).Bind(target => Remove(scoped, source).Map(_ => target)));
            return store.Check(transaction).Match(
                Succ: _ => store.Run(transaction),
                Fail: error => StorageReason.Unsupported.IsCauseOf(error)
                    ? place(store).Bind(target => Remove(store, source).Map(_ => target)
                        | @catch(StorageFailure.CanReplay, cause => Restore(target, cause)))
                    : IO.fail<Preset>(error));

            IO<Preset> Restore(Preset target, Error cause)
                => Names(store)
                    .MapFail(error => new StorageFailure(WriteDisposition.Partial, target, Error.Many(Seq(cause, error))))
                    .Bind(names => names.Exists(row => row.Name == source.Name)
                        ? Remove(store, target)
                            .MapFail(error => new StorageFailure(WriteDisposition.Partial, target, Error.Many(Seq(cause, error)))) >> IO.fail<Preset>(cause)
                        : IO.fail<Preset>(new StorageFailure(WriteDisposition.Partial, target, cause)));
        }
    }

    public static Fin<Stored> Folder(SettingsLocation location, string owner)
        => from part in NamePart.From(owner)
           from valid in Fault.Unless(string.Equals(part.To(), owner, StringComparison.Ordinal), RhinoReason.Unqualified, owner)
           from root in Scheme.Current.Folder(location).MapFail(error => Fault.Of(RhinoReason.Unavailable, location, inner: error))
           from folder in FolderPath.From(Path.Join(root.To(), nameof(Stock.Presets)))
           select new Stored(new FolderAddress(folder), owner);
}

public sealed record Preset(PresetName Name, Fin<ValueSet> Values) {
    public Option<PresetTier.Stored> Tier { get; init; }
    internal Option<Revision> Revision { get; init; }

    public static Preset Of(PresetName name, Seq<ValueSet> parts) => new(name, ValueSet.Of(parts));

    internal Fin<PresetTier.Stored> Storage => Tier.ToFin(Fault.Of(RhinoReason.Missing, Name));

    internal Precondition Condition
        => Revision.Match<Precondition>(
            Some: static revision => new Precondition.Matching(revision),
            None: static () => new Precondition.Exists());
}

public sealed record PresetShelf(Seq<(PresetTier Tier, Seq<Preset> Presets)> Tiers) {
    private static readonly System.Collections.Generic.Comparer<string> s_order = System.Collections.Generic.Comparer<string>.Create(Localization.LogicalSort);

    public Seq<(PresetTier Tier, Seq<Preset> Presets)> Tiers { get; } = Tiers;

    public Seq<Preset> Listed { get; } = toSeq(Tiers
        .Bind(static row => row.Tier switch {
            PresetTier.Stock => row.Presets,
            PresetTier.Stored => toSeq(row.Presets.OrderBy(static preset => (string)preset.Name, s_order)),
        })
        .DistinctBy(static preset => preset.Name)).Strict();

    public Option<Preset> Find(PresetName name) => Listed.Find(preset => preset.Name == name);

    public Option<Preset> Current(ValueSet captured, HashSet<EntryKey> locks) => Listed.Find(preset => preset.Values.Exists(values => Matches(values, captured, locks)));

    public static ValueDiff Preview(ValueSet values, ValueSet captured, HashSet<EntryKey> locks) => captured.Diff(new ValueSet(Common(values, captured, locks) + captured.Entries));

    public static bool Matches(ValueSet values, ValueSet captured, HashSet<EntryKey> locks)
        => Common(values, captured, locks) is { IsEmpty: false } shared && shared == captured.Entries.Intersect(shared.Keys);

    private static HashMap<EntryKey, string> Common(ValueSet values, ValueSet captured, HashSet<EntryKey> locks) => values.Addressed(captured.Targets, locks).Intersect(captured.Entries.Keys);
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed record PresetBinding(
    Seq<PresetTier> Tiers, IO<Instant> Now, IO<ValueSet> Shown, IO<HashSet<EntryKey>> Locked, Func<ValueSet, IO<ValueDiff>> Commit) {

    // --- [READS]

    private Seq<PresetTier.Stored> Stores => toSeq(Tiers.OfType<PresetTier.Stored>()).Distinct();

    public IO<PresetShelf> Shelf => Tiers.MapM(tier => Listing(tier).Map(presets => (tier, presets))).Map(static rows => new PresetShelf(rows));

    private IO<Seq<Preset>> Listing(PresetTier tier)
        => tier switch {
            PresetTier.Stock { Presets: var presets } => IO.pure(presets),
            PresetTier.Stored stored => stored.Address.Use(Now, stored.Read),
        };

    public IO<Source<Unit>> Changed
        => Stores.MapM(Changes).Map(static sources => sources.IsEmpty ? Source.empty<Unit>() : Source.merge(sources)).BracketFail();

    private IO<Source<Unit>> Changes(PresetTier.Stored tier)
        => Scopes.Started<Source<Unit>>(publish => tier.Address.Use(Now, store =>
            store.Run(ChangeNotice.Subscribe(tier.Collection)).Using(subscription =>
                from changes in IO.lift(static () => Conduit.make(Buffer<Unit>.Newest(1)))
                from observed in (publish(changes.Source) >>
                    subscription.Notices.ReduceIO(unit, (_, _) => changes.Post(unit).Map(static _ => Reduced.Continue(unit))))
                    .Ensuring(outcome => outcome.Match(Succ: _ => changes.Complete(), Fail: changes.Fail))
                select unit)));

    private IO<(ValueSet Values, HashSet<EntryKey> Locks)> Selection => Shown.Bind(values => Locked.Map(locks => (values, locks)));

    public IO<Option<Preset>> Current(PresetShelf shelf) => Selection.Map(held => shelf.Current(held.Values, held.Locks));

    public IO<ValueDiff> Apply(Preset preset) => Selection.Bind(held => Apply(preset, held.Values, held.Locks));

    private IO<ValueDiff> Apply(Preset preset, ValueSet captured, HashSet<EntryKey> locks)
        => IO.lift(preset.Values).Bind(values => values.Addressed(captured.Targets, locks) switch {
            { IsEmpty: true } => IO.pure(ValueDiff.Unchanged),
            var entries => Commit(new ValueSet(entries)),
        });

    public IO<ValueDiff> Stepped(int steps)
        => from shelf in Shelf
           from held in Selection
           let listed = shelf.Listed
           let current = shelf.Current(held.Values, held.Locks)
           let at = current.Map(selected => listed.TakeWhile(preset => preset.Name != selected.Name).Count).IfNone(steps > 0 ? -1 : 0)
           from diff in listed.At((int)Euclid.Modulus((long)at + steps, int.Max(listed.Count, 1))).Match(
               Some: preset => Apply(preset, held.Values, held.Locks),
               None: static () => IO.pure(ValueDiff.Unchanged))
           select diff;

    // --- [WRITES]

    public IO<Preset> Save(PresetName name, PresetTier.Stored tier) => Shown.Bind(static shown => IO.lift(shown.Shared())).Bind(values => Create(name, tier, values));

    public IO<Preset> Replace(Preset preset)
        => from tier in IO.lift(preset.Storage)
           from shown in Shown
           from values in IO.lift(shown.Shared())
           from replaced in tier.Address.Use(Now, store => tier.Put(store, preset.Name, values, preset.Condition))
           select replaced;

    public IO<Preset> Rename(Preset preset, PresetName to)
        => from tier in IO.lift(preset.Storage)
           from values in IO.lift(preset.Values)
           from renamed in string.Equals(preset.Name, to, StringComparison.Ordinal)
               ? IO.pure(preset)
               : Create(to, tier, values, Some(preset))
           select renamed;

    public IO<Unit> Delete(Preset preset) => IO.lift(preset.Storage).Bind(tier => tier.Address.Use(Now, store => tier.Remove(store, preset)));

    public IO<Preset> Import(FilePath source, PresetTier.Stored tier)
        => from name in IO.lift(PresetName.Validated(Path.GetFileNameWithoutExtension(source.To())))
           from read in FilePublication.Read<ValueSet>(source, ValueSetContext.Default.ValueSet)
           from values in IO.lift(read.ToFin(Fault.Of(RhinoReason.Missing, source)))
           from added in Create(name, tier, values)
           select added;

    public static IO<Unit> Export(Preset preset, FilePath target) => IO.lift(preset.Values).Bind(values => FilePublication.Write(target, values, ValueSetContext.Default.ValueSet));

    // --- [NAMES]

    private static readonly Ref<HashSet<(PresetTier.Stored Tier, PresetName Name)>> s_pending = Ref(HashSet<(PresetTier.Stored Tier, PresetName Name)>());

    private IO<Preset> Create(PresetName name, PresetTier.Stored tier, ValueSet values, Option<Preset> source = default) {
        Seq<PresetTier.Stored> stores = tier.Cons(Stores.Filter(other => other != tier)).Strict();
        HashSet<(PresetTier.Stored Tier, PresetName Name)> keys = toHashSet(stores.Map(item => (item, name)));
        IO<Unit> claim = s_pending.Exchange(held => held.Overlaps(keys) ? held : held.Union(keys))
            .Bind(prior => IO.lift(Fault.Unless(!prior.Overlaps(keys), RhinoReason.Taken, name)));

        return (from stock in IO.lift(Fault.Unless(!Tiers.OfType<PresetTier.Stock>().Any(row => row.Presets.Exists(held => held.Name == name)), RhinoReason.Taken, name))
                from at in Now
                from reserved in Scopes.Acquired(claim, _ => s_pending.Exchange(held => held.Except(keys)).Map(unit))
                from added in tier.Address.Use(IO.pure(at), store => Placed(store, at))
                select added).Bracket();

        IO<Preset> Placed(Store store, Instant at)
            => from names in tier.Names(store)
               from free in IO.lift(Available(names))
               from current in IO.lift(source.Traverse(original => original.Condition.Met(
                   names.Find(row => row.Name == original.Name).Map(static row => row.Revision), original.Name)).As())
               from others in stores.Tail.IterM(other => other.Address.Use(IO.pure(at), connection => other.Names(connection).Bind(rows => IO.lift(Available(rows)))))
               from created in Publish(store).Uninterrupted
               select created;

        Fin<Unit> Available(Seq<(PresetName Name, Revision Revision)> names) => Fault.Unless(!names.Exists(row => row.Name == name), RhinoReason.Taken, name);

        IO<Preset> Publish(Store store)
            => source.Match(Some: original => tier.Move(store, original, Put), None: () => Put(store));

        IO<Preset> Put(Store store) => tier.Put(store, name, values, new Precondition.Absent());
    }
}
