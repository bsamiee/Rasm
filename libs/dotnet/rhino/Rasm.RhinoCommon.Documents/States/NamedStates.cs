using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rhino;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.States;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union TableSource(RhinoDoc, File3dm);

[ValueObject<string>(SkipIParsable = true)]
[ValidationError<Fault<RhinoReason>>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class StateName {
    [MethodShape]
    public static Fin<StateName> Validated(string value) => TryCreate(value, out StateName? name, out Fault<RhinoReason>? fault) ? name : fault;

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref string value)
        => validationError = value.Length > 0 && !value.Contains('\0', StringComparison.Ordinal) ? null : Fault.Of(RhinoReason.Invalid, value);
}

public sealed record NamedEntry(NamedTable Table, string Name, Option<Guid> Id) {
    internal static IEqualityComparer<NamedEntry> Identity { get; } = EqualityComparer<NamedEntry>.Create(
        static (left, right) => (left, right) is ( { } held, { } next)
            && held.Table == next.Table
            && held.Id == next.Id
            && (held.Id.IsSome || held.Table.Comparer.Equals(held.Name, next.Name)),
        static entry => entry.Id.IsSome ? entry.Id.GetHashCode() : entry.Table.Comparer.GetHashCode(entry.Name));
}

public abstract record NamedState(NamedTable Table, StateName Name) {
    protected internal abstract IO<Unit> Save(RhinoDoc doc);

    protected internal abstract IO<Unit> Restore(RhinoDoc doc);

    protected internal virtual IO<DocumentHold> Hold(RhinoDoc doc) => Table.Hold(doc, None);

    protected internal virtual bool CoversObjects => false;

    protected internal virtual IO<bool> Matches(RhinoDoc doc, NamedEntry entry) => IO.pure(value: false);
}

public sealed record NamedChange {
    public NamedTable Table { get; }

    internal Func<Seq<NamedEntry>, Fin<Seq<NamedEntry>>> Projected { get; }

    internal Func<RhinoDoc, IO<Unit>> Run { get; }

    internal Option<Func<File3dm, IO<Unit>>> Filed { get; init; }

    internal bool Redraws { get; init; }

    private NamedChange(NamedTable table, Func<Seq<NamedEntry>, Fin<Seq<NamedEntry>>> projected, Func<RhinoDoc, IO<Unit>> run) => (Table, Projected, Run) = (table, projected, run);

    // --- [CHANGES]

    public static implicit operator NamedChange(NamedState state) => Save(state);

    public static NamedChange Save(NamedState state) => new(state.Table, entries => state.Table.Accepted(state.Name).Map(_ => state.Table.Including(entries, state.Name)), state.Save);

    public static NamedChange Restore(NamedState state)
        => new(
            state.Table,
            entries => state.Table.Present(entries, state.Name).Map(_ => entries),
            doc => EditTransaction.Held(state.Hold(doc), state.Restore(doc), state.CoversObjects)) {
            Redraws = true,
        };

    public static NamedChange Rename(NamedEntry entry, StateName name)
        => new(entry.Table, entries => entry.Table.Renamed(entries, entry, name), doc => entry.Table.Rename(doc, entry, name)) {
            Filed = Some<Func<File3dm, IO<Unit>>>(file => entry.Table.Rename(file, entry, name)),
        };

    public static NamedChange Delete(NamedEntry entry)
        => new(entry.Table, entries => entry.Table.Present(entries, entry).Map(found => entries.Filter(held => held != found)), doc => entry.Table.Delete(doc, entry)) {
            Filed = Some<Func<File3dm, IO<Unit>>>(file => entry.Table.Delete(file, entry)),
        };

    public static NamedChange Transform(NamedEntry entry, Transform transform)
        => new(
            entry.Table,
            entries => (entry.Table.Present(entries, entry), entry.Table.Supported(entry.Table.TransformEntry)).Apply((_, _) => entries).As(),
            doc => IO.lift(() => entry.Table.Supported(entry.Table.TransformEntry)).Bind(write => write(doc, entry, transform))) {
            Redraws = true,
        };

    public static NamedChange Import(NamedTable table, FilePath path, Option<Seq<StateName>> names = default)
        => new(
            table,
            entries => table.Supported(table.Import).Map(_ => names.IfNone([]).Fold(entries, (held, name) => table.Including(held, name))),
            doc => IO.lift(() => table.Supported(table.Import)).Bind(write => write(doc, path, names)));

    // --- [PLANNING]

    public static Fin<Seq<NamedChange>> Plan(
        Seq<NamedEntry> held, Seq<NamedState> desired, Seq<NamedTable> prune, Option<Func<NamedEntry, NamedState, bool>> unchanged = default)
        => map((held.ToLookup(static entry => entry.Table), desired.ToLookup(static state => state.Table)), (entries, states) =>
            toSeq(states.Select(static rows => rows.Key).Union(entries.Select(static rows => rows.Key)))
                .Traverse(table => RowPlan.Of(
                    toSeq(entries[table]), toSeq(states[table]), static entry => entry.Name, static state => (string)state.Name, table.Comparer,
                    Conversions.Present(prune.Exists(pruned => pruned == table), Prune.Delete)))
                .As()
                .Map(plans => plans.Flatten().Choose(step => step switch {
                    RowPlan<NamedEntry, NamedState>.Create { Spec: var spec } => Some(Save(spec)),
                    RowPlan<NamedEntry, NamedState>.Change { Row: var row, Spec: var spec } =>
                        unchanged.Exists(same => same(row, spec)) ? Option<NamedChange>.None : Some(Save(spec)),
                    RowPlan<NamedEntry, NamedState>.Remove { Row: var row } => Some(Delete(row)),
                    RowPlan<NamedEntry, NamedState>.Order => Option<NamedChange>.None,
                }).Strict()));

    public static IO<Seq<NamedChange>> Plan(RhinoDoc doc, Seq<NamedState> desired, Seq<NamedTable> prune)
        => (from held in NamedStates.Read(doc, (desired.Map(static state => state.Table) + prune).Distinct().Strict())
            from matched in desired.MapM(state => state.Table.Find(held, state.Name).Traverse(entry => state.Matches(doc, entry)).As()
                .Map(found => Conversions.Present(found.IfNone(noneValue: false), state)))
            let same = toHashSet(matched.Somes())
            from changes in IO.lift(() => Plan(held, desired, prune, Some<Func<NamedEntry, NamedState, bool>>((_, state) => same.Contains(state))))
            select changes).OnMainThread;
}

public sealed record NamedEvent(Option<NamedEntry> Before, Option<NamedEntry> After) {
    public static HostEvent<Seq<NamedEvent>> Changed(ReadModel<Seq<NamedEntry>> catalog, RhinoDoc doc)
        => catalog.Changed(doc).Choose(static change => Some(Between(change.Before, change.After)).Filter(static events => !events.IsEmpty));

    public static Seq<NamedEvent> Between(Seq<NamedEntry> before, Seq<NamedEntry> after)
        => (toSeq(before.LeftJoin(after, static held => held, static held => held, static (held, next) => new NamedEvent(held, Optional(next)), NamedEntry.Identity))
                .Filter(static change => change.Before.Map(static entry => entry.Name) != change.After.Map(static entry => entry.Name))
            + toSeq(after.Except(before, NamedEntry.Identity)).Map(static entry => new NamedEvent(None, entry))).Strict();
}

public abstract class NamedTable(IEqualityComparer<string> comparer) {
    private static readonly string s_aside = Guid.NewGuid().ToString("N");

    // --- [CONTRACT]

    public IEqualityComparer<string> Comparer => comparer;

    public virtual HostEvent<uint> Marks => DocumentEvents.PropertiesChanged.Marks();

    public abstract IO<Seq<NamedEntry>> Entries(RhinoDoc doc);

    public virtual IO<Seq<NamedEntry>> Entries(File3dm file) => IO.fail<Seq<NamedEntry>>(Fault.Of(RhinoReason.Unsupported, (Table: this, Source: typeof(File3dm))));

    protected internal abstract IO<Unit> Rename(RhinoDoc doc, NamedEntry entry, StateName name);

    protected internal virtual IO<Unit> Rename(File3dm file, NamedEntry entry, StateName name) => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (Table: this, entry.Name)));

    protected internal abstract IO<Unit> Delete(RhinoDoc doc, NamedEntry entry);

    protected internal virtual IO<Unit> Delete(File3dm file, NamedEntry entry) => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (Table: this, entry.Name)));

    protected internal abstract IO<DocumentHold> Hold(RhinoDoc doc, Option<Seq<Guid>> viewports);

    protected internal virtual Fin<Unit> Accepted(StateName entry) => unit;

    // --- [CAPABILITIES]

    public virtual Option<Func<RhinoDoc, NamedEntry, IO<Seq<Guid>>>> Members => None;

    public virtual Option<Func<RhinoDoc, Guid, IO<Option<NamedEntry>>>> Current => None;

    protected internal virtual Option<Func<RhinoDoc, NamedEntry, Transform, IO<Unit>>> TransformEntry => None;

    protected internal virtual Option<Func<RhinoDoc, FilePath, Option<Seq<StateName>>, IO<Unit>>> Import => None;

    protected internal virtual Option<Func<RhinoDoc, Seq<NamedEntry>, File3dm, IO<Unit>>> Archive => None;

    public override string ToString() => GetType().Name;

    // --- [ROWS]

    public Option<NamedEntry> Find(Seq<NamedEntry> entries, string entry) => entries.Find(held => held.Table == this && Comparer.Equals(held.Name, entry));

    internal Seq<NamedEntry> Including(Seq<NamedEntry> entries, string entry) => Find(entries, entry).IsSome ? entries : entries.Add(new NamedEntry(this, entry, None));

    internal Fin<NamedEntry> Present(Seq<NamedEntry> entries, string entry) => Find(entries, entry).ToFin(Missing(entry));

    internal Fin<NamedEntry> Present(Seq<NamedEntry> entries, NamedEntry entry)
        => Present(entries, entry.Name).Bind(found => entry.Id.IsNone || entry.Id == found.Id
            ? Fin.Succ(found)
            : Fault.Of(RhinoReason.Mismatched, (entry, found)));

    internal Fin<Seq<NamedEntry>> Renamed(Seq<NamedEntry> entries, NamedEntry entry, StateName next)
        => from found in Present(entries, entry)
           from accepted in Accepted(next)
           from free in Fault.Unless(Find(entries, next).ForAll(taken => taken == found), RhinoReason.Taken, (string)next)
           select entries.Map(held => held == found ? held with { Name = next } : held);

    internal Fin<T> Supported<T>(Option<T> operation, [CallerArgumentExpression(nameof(operation))] string expression = "")
        => operation.ToFin(Fault.Of(RhinoReason.Unsupported, (Table: this, expression)));

    protected internal Fault<RhinoReason> Missing(string entry) => Fault.Of(RhinoReason.Missing, (Table: this, entry));

    protected static IO<Unit> Reversible(RhinoDoc doc, NamedEntry entry, StateName name, Func<RhinoDoc, string, string, IO<Unit>> host)
        => UndoRecords.Write(
            doc,
            $"{nameof(Rename)} {entry.Name}",
            IO.pure((From: (string)name, To: entry.Name)),
            names => host(doc, names.From, names.To),
            (From: entry.Name, To: (string)name));

    // --- [ASIDE]

    protected static string AsideName() => $"{s_aside}{Guid.NewGuid():N}";

    protected static bool Shown(string name) => !name.StartsWith(s_aside, StringComparison.Ordinal);

    protected static IO<Unit> Removed(string name, Func<string, bool> holds, Func<string, string, IO<Unit>> rename, Func<string, IO<Unit>> delete)
        => IO.lift(AsideName).Bind(aside => EditTransaction.Held(
            IO.pure(new DocumentHold(
                when(IO.lift(() => holds(aside)), rename(aside, name)).As(),
                when(IO.lift(() => holds(aside)), delete(aside)).As())),
            rename(name, aside)));

    // --- [EXCHANGE]

    protected internal IO<Unit> Imported<T>(
        RhinoDoc doc, FilePath path, Option<Seq<StateName>> names, Func<File3dm, IEnumerable<T>> rows, Func<T, string> entry, Func<T, Transform, IO<Unit>> write)
        => Archives.Use(path, read =>
            from stored in IO.lift(() => Conversions.Rows(rows(read.Model)))
            let named = stored.ToLookup(entry, Comparer)
            from chosen in IO.lift(names.Match(Some: wanted => wanted.Traverse(held => toSeq(named[held]).Head.ToFin(Missing(held))).As(), None: () => stored))
            from scaling in Archives.Scaling(read.Model, doc)
            from written in chosen.IterM(row => write(row, scaling))
            select written, Some((Tables: File3dm.TableTypeFilter.Settings, Objects: File3dm.ObjectTypeFilter.None)));

    protected static Fin<double> Dilation(Transform xform)
        => Fault.Unless(
            xform.DecomposeSimilarity(out _, out double dilation, out _, RhinoMath.SqrtEpsilon) is not TransformSimilarityType.NotSimilarity,
            RhinoReason.Invalid,
            xform)
            .Map(_ => Math.Abs(dilation));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class NamedStates {
    private static readonly Atom<(uint Document, ulong Run)> s_applied = Atom((Document: 0u, Run: 0UL));

    // --- [CATALOG]

    public static IO<Seq<NamedEntry>> Read(TableSource source, Seq<NamedTable> tables)
        => tables.MapM(table => source switch {
            RhinoDoc doc => table.Entries(doc),
            File3dm file => table.Entries(file),
        })
            .Map(static entries => entries.Flatten().Strict());

    public static ReadModel<Seq<NamedEntry>> Catalog(Seq<NamedTable> tables)
        => new(
            tables.Map(static table => table.Marks).Distinct().Fold(
                DocumentEvents.Opened.Marks() + DocumentEvents.UndoRedone.Marks() + HostEvent.Of(s_applied).Choose(static applied => Some(applied.Document)),
                static (marks, table) => marks + table),
            doc => Read(doc, tables));

    public static IO<Unit> Export(RhinoDoc doc, Seq<NamedEntry> entries, FilePath path)
        => IO.lift(() => toSeq(entries.GroupBy(static entry => entry.Table))
                .Traverse(static held => held.Key.Supported(held.Key.Archive).Map(archive => (Archive: archive, Entries: toSeq(held))))
                .As())
            .Bind(rows => use(static () => new File3dm()).Bind(archive =>
                    (IO.lift(() => {
                        archive.Settings.ModelUnits = doc.ModelUnits;
                        archive.Settings.PageUnits = doc.PageUnits;
                        archive.Settings.ModelAbsoluteTolerance = doc.ModelAbsoluteTolerance;
                        archive.Settings.ModelRelativeTolerance = doc.ModelRelativeTolerance;
                        archive.Settings.ModelAngleToleranceRadians = doc.ModelAngleToleranceRadians;
                        archive.Settings.ModelDistanceDisplayMode = doc.ModelDistanceDisplayMode;
                        archive.Settings.ModelDistanceDisplayPrecision = doc.ModelDistanceDisplayPrecision;
                        archive.Settings.PageAbsoluteTolerance = doc.PageAbsoluteTolerance;
                        archive.Settings.PageRelativeTolerance = doc.PageRelativeTolerance;
                        archive.Settings.PageAngleToleranceRadians = doc.PageAngleToleranceRadians;
                        archive.Settings.PageDistanceDisplayMode = doc.PageDistanceDisplayMode;
                        archive.Settings.PageDistanceDisplayPrecision = doc.PageDistanceDisplayPrecision;
                    })
                        >> rows.MapM(row => row.Archive(doc, row.Entries, archive)).Map(unit)).OnMainThread
                    >> IO.liftAsync(env => Task.Run(() => Archives.Write(archive, path).RunAsync(env).AsTask(), env.Token)).Map(unit))
                .Bracket());

    // --- [CHANGES]

    public static IO<Seq<NamedEvent>> Apply(TableSource source, Seq<NamedChange> changes) {
        IO<Seq<NamedEntry>> read = Read(source, changes.Map(static change => change.Table).Distinct().Strict());
        IO<Seq<NamedEntry>> before = read.Bind(entries => IO.lift(() => changes.FoldM(entries, static (held, change) => change.Projected(held)).As()).Map(_ => entries));
        return source switch {
            RhinoDoc doc => (from held in before
                             from left in Commits.Write(
                                     doc,
                                     changes.IterM(change => change.Run(doc)) >> read,
                                     Conversions.Present<Redraw>(changes.Exists(static change => change.Redraws), new Redraw.AllViews(Deferred: true)))
                                 .Ensuring(s_applied.SwapIO(applied => (doc.RuntimeSerialNumber, applied.Run + 1)))
                             select NamedEvent.Between(held, left)).OnMainThread,
            File3dm file => from held in before
                            from writes in IO.lift(() => changes
                                .Traverse(static change => change.Filed.ToFin(Fault.Of(RhinoReason.Unsupported, (change.Table, Source: typeof(File3dm)))))
                                .As())
                            from left in writes.IterM(write => write(file)) >> read
                            select NamedEvent.Between(held, left),
        };
    }

    // --- [HOLDS]

    public static IO<T> Held<T>(RhinoDoc doc, Seq<NamedTable> tables, HoldScope scope, IO<T> body)
        => DocumentHold.Run(doc, scope, DocumentHold.Sequence(tables.Distinct(), table => table.Hold(doc, scope.Viewports)), body).OnMainThread;
}
