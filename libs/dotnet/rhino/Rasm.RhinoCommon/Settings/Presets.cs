using MathNet.Numerics;
using NodaTime;
using Rasm.Data;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.Telemetry;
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
        internal IO<Seq<(PresetName Name, Revision Revision)>> Names(Store store)
            => store.Run(Document.List(Collection)).Map(static rows => rows.Choose(static row =>
                PresetName.Validated(row.Key).ToOption().Map(name => (name, row.Revision))).Strict());

        internal IO<Preset> Read(Store store, PresetName name, Revision revision)
            => store.Run(Document.Get<ValueSet>(Collection, name, ValueSetContext.Default.ValueSet))
                .Map(found => found switch {
                    Envelope<Stored<ValueSet>, Stored<EncodedBytes>>.Decoded { Value: var entry }
                        => new Preset(name, entry.Value) { Tier = Some(this), Revision = Some(entry.Revision) },
                    Envelope<Stored<ValueSet>, Stored<EncodedBytes>>.Newer { Raw: var entry }
                        => new Preset(name, Fault.Of(RhinoReason.Unreadable, (name, entry.SchemaVersion))) { Tier = Some(this), Revision = Some(entry.Revision) },
                    Envelope<Stored<ValueSet>, Stored<EncodedBytes>>.Absent
                        => new Preset(name, Fault.Of(RhinoReason.Missing, name)) { Tier = Some(this), Revision = Some(revision) },
                })
                | @catch(static error => !error.IsCancellation, error => IO.pure(new Preset(name, error) { Tier = Some(this), Revision = Some(revision) }));

        internal IO<Preset> Put(Store store, PresetName name, ValueSet values, Precondition condition)
            => store.Run(Document.Put(Collection, name, values, ValueSetContext.Default.ValueSet, Some(condition)))
                .Map(revision => new Preset(name, values) { Tier = Some(this), Revision = Some(revision) })
                .MapFail(error => DataReason.Taken.IsCauseOf(error) ? Fault.Of(RhinoReason.Taken, name, inner: error) : error);

        internal IO<Unit> Remove(Store store, Preset preset)
            => store.Run(Document.Delete(Collection, preset.Name, Some(preset.Condition)))
                .Bind(removed => IO.lift(Fault.Unless(removed, RhinoReason.Missing, preset.Name)));

        internal IO<Unit> Move(Store store, Preset source, Preset target)
            => Remove(store, source) | @catch(error => Names(store)
                .Bind(names => when(names.Exists(row => row.Name == source.Name), Remove(store, target)).As())
                .MapFail(failed => Error.Many(Seq(error, failed))) >> IO.fail<Unit>(error));
    }

    public static Fin<Stored> Folder(SettingsLocation location, string owner)
        => from part in NamePart.From(owner)
           from valid in Fault.Unless(string.Equals(part.To(), owner, StringComparison.Ordinal), RhinoReason.Unqualified, owner)
           from root in Try.lift(() => Scheme.Current.Folder(location)).Run().MapFail(error => Fault.Of(RhinoReason.Unavailable, location, inner: error))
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
            PresetTier.Stored stored => stored.Address.Use(Now, store =>
                stored.Names(store).Bind(names => names.MapM(row => stored.Read(store, row.Name, row.Revision)))),
        };

    public IO<Source<Unit>> Changed
        => Stores.MapM(tier => Scopes.Acquired(tier.Address.Open(Now), static store => IO.liftVAsync(() => store.DisposeAsync().ToUnit()))
                .Bind(store => store.Run(ChangeNotice.Watch(tier.Collection))))
            .Map(static sources => sources.IsEmpty ? Source.empty<Unit>() : Source.merge(sources).Map(static _ => unit));

    public IO<Option<Preset>> Current(PresetShelf shelf)
        => from captured in Shown
           from locks in Locked
           select shelf.Current(captured, locks);

    public IO<ValueDiff> Apply(Preset preset)
        => from captured in Shown
           from locks in Locked
           from diff in Apply(preset, captured, locks)
           select diff;

    private IO<ValueDiff> Apply(Preset preset, ValueSet captured, HashSet<EntryKey> locks)
        => IO.lift(preset.Values).Bind(values => values.Addressed(captured.Targets, locks) switch {
            { IsEmpty: true } => IO.pure(ValueDiff.Unchanged),
            var entries => Commit(new ValueSet(entries)),
        });

    public IO<ValueDiff> Stepped(int steps)
        => from shelf in Shelf
           from captured in Shown
           from locks in Locked
           let listed = shelf.Listed
           let current = shelf.Current(captured, locks)
           let at = current.Map(held => listed.TakeWhile(preset => preset.Name != held.Name).Count).IfNone(steps > 0 ? -1 : 0)
           from diff in listed.At((int)Euclid.Modulus((long)at + steps, int.Max(listed.Count, 1))).Match(
               Some: preset => Apply(preset, captured, locks),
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
               from others in stores.Tail.MapM(other => other.Address.Use(IO.pure(at), connection => other.Names(connection).Bind(rows => IO.lift(Available(rows)))))
               from created in Publish(store).Uninterrupted
               select created;

        Fin<Unit> Available(Seq<(PresetName Name, Revision Revision)> names) => Fault.Unless(!names.Exists(row => row.Name == name), RhinoReason.Taken, name);

        IO<Preset> Publish(Store store)
            => from target in tier.Put(store, name, values, new Precondition.Absent())
               from moved in source.Traverse(original => tier.Move(store, original, target)).As()
               select target;
    }
}
