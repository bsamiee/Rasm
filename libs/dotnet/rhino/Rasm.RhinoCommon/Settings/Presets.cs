using MathNet.Numerics;
using NodaTime;
using Rasm.Data;
using Rasm.Data.Documents;
using Rasm.Data.Files;
using Rasm.Data.Notices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.PlugIns;
using Rasm.Traversals;
using Rhino.UI;

namespace Rasm.RhinoCommon.Settings;

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<string>(SkipIParsable = true)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class PresetName {
    public static Fin<PresetName> Validated(string value) => TryCreate(value, out PresetName? name, out Fault<RhinoReason>? fault) ? name : fault;

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref string value)
        => (validationError, value) = value.Trim() switch {
            var trimmed when NamePart.From(trimmed).ToOption().Exists(part => string.Equals(part.To(), trimmed, StringComparison.Ordinal)) => (default(Fault<RhinoReason>?), trimmed),
            _ => (Fault.Of(RhinoReason.Unqualified, value), value),
        };
}

public closed record PresetTier {
    public sealed record Stock(Seq<Preset> Presets) : PresetTier;

    public sealed record Stored(StoreAddress Address, string Collection) : PresetTier;

    public static Fin<Stored> Folder(SettingsLocation location, string owner)
        => Scheme.Current.Folder(location).Bind(root => FolderPath.From(Path.Join(root.To(), nameof(Stock.Presets)))).Map(folder => new Stored(new FolderAddress(folder), owner));
}

public sealed record Preset(PresetName Name, Fin<ValueSet> Values) {
    public Option<PresetTier.Stored> Tier { get; init; }

    public static Preset Of(PresetName name, Seq<ValueSet> parts) => new(name, ValueSet.Of(parts));
}

public sealed record PresetShelf(Seq<(PresetTier Tier, Seq<Preset> Presets)> Tiers) {
    private static readonly System.Collections.Generic.Comparer<string> s_order = System.Collections.Generic.Comparer<string>.Create(Localization.LogicalSort);

    public Seq<Preset> Listed
        => toSeq(Tiers
            .Bind(static row => row.Tier switch {
                PresetTier.Stock => row.Presets,
                PresetTier.Stored => toSeq(row.Presets.OrderBy(static preset => (string)preset.Name, s_order)),
            })
            .DistinctBy(static preset => preset.Name));

    public Option<Preset> Find(PresetName name) => Listed.Find(preset => preset.Name == name);

    public Option<Preset> Current(ValueSet captured, HashSet<EntryKey> locks) => Listed.Find(preset => preset.Values.Exists(values => Matches(values, captured, locks)));

    public static ValueDiff Preview(ValueSet values, ValueSet captured, HashSet<EntryKey> locks)
        => captured.Diff(new ValueSet(values.Entries.Intersect(captured.Entries.Keys)).Over(captured, locks));

    public static bool Matches(ValueSet values, ValueSet captured, HashSet<EntryKey> locks)
        => toSeq(values.Entries.AsIterable())
                .Filter(entry => !locks.Contains(entry.Key))
                .Choose(entry => captured.Entries.Find(entry.Key).Map(held => string.Equals(held, entry.Value, StringComparison.Ordinal))) switch {
            { IsEmpty: true } => false,
                    var same => same.ForAll(identity),
                };
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed record PresetBinding(
    Seq<PresetTier> Tiers, IO<Instant> Now, IO<ValueSet> Shown, IO<HashSet<EntryKey>> Locked, Func<ValueSet, IO<ValueDiff>> Commit) {

    // --- [READS]

    public IO<PresetShelf> Shelf => Tiers.MapM(tier => Listing(tier).Map(presets => (Tier: tier, Presets: presets))).Map(static rows => new PresetShelf(rows));

    public HostEvent<Unit> Changed
        => new(nameof(PresetBinding), deliver => Tiers
            .Choose(static tier => tier switch {
                PresetTier.Stored stored => Some(stored),
                PresetTier.Stock => None,
            })
            .MapM(stored => useAsync(stored.Address.Open(Now)).Bind(store => store.Run(ChangeNotice.Watch(stored.Collection))))
            .Bind(sources => HostEvent.Of(Source.merge(sources)).Signal.Subscribe(deliver)));

    public IO<Option<Preset>> Current(PresetShelf shelf)
        => from captured in Shown
           from locks in Locked
           select shelf.Current(captured, locks);

    // --- [WRITES]

    public IO<ValueDiff> Apply(Preset preset) => IO.lift(preset.Values).Bind(Commit);

    public IO<ValueDiff> Stepped(int steps)
        => from shelf in Shelf
           from current in Current(shelf)
           let listed = shelf.Listed
           let at = current.Map(held => listed.TakeWhile(preset => preset.Name != held.Name).Count).IfNone(steps > 0 ? -1 : 0)
           from diff in listed.At(Euclid.Modulus(at + steps, int.Max(listed.Count, 1))).Match(Some: Apply, None: static () => IO.pure(ValueDiff.Unchanged))
           select diff;

    public IO<Preset> Save(PresetName name, PresetTier.Stored into) => Shown.Bind(values => Added(name, into, values));

    public IO<Preset> Replace(Preset preset)
        => from tier in IO.lift(Tiered(preset))
           from values in Shown
           from written in Put(tier, preset.Name, values)
           select preset with { Values = values };

    public IO<Preset> Rename(Preset preset, PresetName to)
        => from tier in IO.lift(Tiered(preset))
           from free in Free(to, held => held.Tier == Some(tier) && held.Name == preset.Name)
           from values in IO.lift(preset.Values)
           from moved in tier.Address.Use(Now, store =>
               from written in store.Run(Document.Put(tier.Collection, to, values, ValueSetContext.Default.ValueSet))
               from removed in when(to != preset.Name, store.Run(Document.Delete(tier.Collection, preset.Name)).Map(static _ => unit)).As()
               select unit)
           select preset with { Name = to };

    public IO<Unit> Delete(Preset preset)
        => IO.lift(Tiered(preset)).Bind(tier => tier.Address.Use(Now, store => store.Run(Document.Delete(tier.Collection, preset.Name)))).Map(static _ => unit);

    public IO<Preset> Import(FilePath source, PresetTier.Stored into)
        => from name in IO.lift(PresetName.Validated(Path.GetFileNameWithoutExtension(source.To())))
           from read in FilePublication.Read<ValueSet>(source, ValueSetContext.Default.ValueSet)
           from values in IO.lift(read.ToFin(Fault.Of(RhinoReason.Missing, source)))
           from added in Added(name, into, values)
           select added;

    public static IO<Unit> Export(Preset preset, FilePath target) => IO.lift(preset.Values).Bind(values => FilePublication.Write(target, values, ValueSetContext.Default.ValueSet));

    // --- [TIERS]

    private IO<Seq<Preset>> Listing(PresetTier tier)
        => tier switch {
            PresetTier.Stock { Presets: var presets } => IO.pure(presets),
            PresetTier.Stored stored => stored.Address.Use(Now, store =>
                from rows in store.Run(Document.List(stored.Collection))
                from presets in rows.Choose(static row => PresetName.Validated(row.Key).ToOption()).MapM(name => Read(store, stored, name))
                select presets),
        };

    private static IO<Preset> Read(Store store, PresetTier.Stored tier, PresetName name)
        => store.Run(Document.Get<ValueSet>(tier.Collection, name, ValueSetContext.Default.ValueSet))
            .Bind(found => IO.lift(found.ToFin(Fault.Of(RhinoReason.Missing, name)).Bind(stored => stored switch {
                Stored<ValueSet>.Current { Value: var values } => Fin.Succ(values),
                Stored<ValueSet>.Newer newer => Fault.Of(RhinoReason.Unreadable, (name, newer.Version)),
            })))
            .Try()
            .Run()
            .As()
            .Map(values => new Preset(name, values) { Tier = Some(tier) });

    private IO<Preset> Added(PresetName name, PresetTier.Stored into, ValueSet values)
        => from free in Free(name, static _ => false)
           from written in Put(into, name, values)
           select new Preset(name, values) { Tier = Some(into) };

    private IO<Revision> Put(PresetTier.Stored tier, PresetName name, ValueSet values)
        => tier.Address.Use(Now, store => store.Run(Document.Put(tier.Collection, name, values, ValueSetContext.Default.ValueSet)));

    private IO<Unit> Free(PresetName name, Func<Preset, bool> renamed)
        => from shelf in Shelf
           from free in IO.lift(() => Fault.Unless(!shelf.Tiers.Exists(row => row.Presets.Exists(held => held.Name == name && !renamed(held))), RhinoReason.Taken, name))
           select free;

    private static Fin<PresetTier.Stored> Tiered(Preset preset) => preset.Tier.ToFin(Fault.Of(RhinoReason.Missing, preset.Name));
}
