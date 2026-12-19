using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rhino;
using Rhino.FileIO;
using SuperLinq;

namespace Rasm.RhinoCommon.Documents.States;

// --- [MODELS] --------------------------------------------------------------------------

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

public sealed record NamedWrite(IO<Unit> Revert, IO<Unit> Release) {
    public NamedWrite(IO<Unit> revert) : this(revert, IO.pure(unit)) { }

    public static NamedWrite Undoable { get; } = new(IO.pure(unit));

    public static NamedWrite All(Seq<NamedWrite> writes) => new(Calls.Each(writes.Rev().Map(static write => write.Revert)).Map(unit), Calls.Each(writes.Map(static write => write.Release)).Map(unit));

    internal IO<Unit> Undone => Calls.Each(Seq(Revert, Release)).Map(unit);

    public IO<T> OrUndo<T>(IO<T> body)
        => IO.env.Bind(scope => body.Scoped(Some(scope))
            .Catch(error => Undone.MapFail(failure => Error.Many(Seq(error, failure))) >> IO.fail<T>(error)).As().Uninterrupted);

    internal static IO<NamedWrite> Sequence<T>(Seq<T> rows, Func<T, IO<NamedWrite>> write)
        => IO.env.Bind(scope => rows.FoldM(Seq<NamedWrite>(), (held, row) => write(row).Scoped(Some(scope))
                .Catch(error => All(held).Undone.MapFail(failure => Error.Many(Seq(error, failure))) >> IO.fail<NamedWrite>(error))
                .As().Map(held.Add))
            .Map(All).Uninterrupted);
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
    protected internal abstract IO<NamedWrite> Save(RhinoDoc doc);

    protected internal virtual IO<bool> Matches(RhinoDoc doc, NamedEntry entry) => IO.pure(value: false);
}

public abstract record NamedRestore(NamedTable Table, StateName Name) {
    protected internal abstract IO<NamedWrite> Restore(RhinoDoc doc);
}

public sealed record NamedChange {

    // --- [CHANGES]

    private NamedChange(NamedTable table, string label, Func<Seq<NamedEntry>, Fin<Seq<NamedEntry>>> projected, Func<RhinoDoc, IO<NamedWrite>> run)
        => (Table, Label, Projected, Run, Batches) = (table, label, projected, run, table.Batches);

    public NamedTable Table { get; }

    public string Label { get; }

    internal Func<Seq<NamedEntry>, Fin<Seq<NamedEntry>>> Projected { get; }

    internal Func<RhinoDoc, IO<NamedWrite>> Run { get; }

    internal Option<Func<File3dm, IO<Unit>>> Filed { get; init; }

    internal bool Redraws { get; init; }

    internal bool Batches { get; init; }

    public static implicit operator NamedChange(NamedState state) => Save(state);

    public static implicit operator NamedChange(NamedRestore target) => Restore(target);

    public static NamedChange Save(NamedState state)
        => new(state.Table, $"{nameof(Save)} {state.Name}", entries => state.Table.Accepted(state.Name).Map(_ => state.Table.Including(entries, state.Name)), state.Save);

    public static NamedChange Restore(NamedRestore target)
        => new(target.Table, $"{nameof(Restore)} {target.Name}", entries => target.Table.Present(entries, target.Name).Map(_ => entries), target.Restore) { Redraws = true };

    public static NamedChange Rename(NamedEntry entry, StateName name)
        => new(entry.Table, $"{nameof(Rename)} {entry.Name}", entries => entry.Table.Renamed(entries, entry, name), doc => entry.Table.Rename(doc, entry, name)) {
            Filed = Some<Func<File3dm, IO<Unit>>>(file => entry.Table.Rename(file, entry, name)),
        };

    public static NamedChange Delete(NamedEntry entry)
        => new(
            entry.Table, $"{nameof(Delete)} {entry.Name}",
            entries => entry.Table.Present(entries, entry).Map(found => entries.Filter(held => held != found)),
            doc => entry.Table.Delete(doc, entry)) {
            Filed = Some<Func<File3dm, IO<Unit>>>(file => entry.Table.Delete(file, entry)),
        };

    public static NamedChange Transform(NamedEntry entry, Transform transform)
        => new(
            entry.Table, $"{nameof(Transform)} {entry.Name}",
            entries => (entry.Table.Present(entries, entry), entry.Table.Supported(entry.Table.TransformEntry)).Apply((_, _) => entries).As(),
            doc => IO.lift(() => entry.Table.Supported(entry.Table.TransformEntry)).Bind(write => write(doc, entry, transform))) {
            Redraws = true,
        };

    public static NamedChange Import(NamedTable table, FilePath path, Option<Seq<StateName>> names = default)
        => new(
            table, $"{nameof(Import)} {table}",
            entries => table.Supported(table.Import).Map(_ => names.IfNone([]).Fold(entries, (held, name) => table.Including(held, name))),
            doc => IO.lift(() => table.Supported(table.Import)).Bind(write => write(doc, path, names))) {
            Batches = table.ImportBatches,
        };

    // --- [PLANNING]

    public static Fin<Seq<NamedChange>> Plan(Seq<NamedEntry> held, Seq<NamedState> desired, Seq<NamedTable> prune)
        => Plan(held, desired, prune, static (_, _) => false);

    public static Fin<Seq<NamedChange>> Plan(Seq<NamedEntry> held, Seq<NamedState> desired, Seq<NamedTable> prune, Func<NamedEntry, NamedState, bool> unchanged)
        => Planned(held, desired, prune).Map(plans => plans.Choose(step => step switch {
            RowPlan<NamedEntry, NamedState>.Create { Spec: var spec } => Some(Save(spec)),
            RowPlan<NamedEntry, NamedState>.Change { Row: var row, Spec: var spec } => unchanged(row, spec) ? Option<NamedChange>.None : Some(Save(spec)),
            RowPlan<NamedEntry, NamedState>.Remove { Row: var row } => Some(Delete(row)),
            RowPlan<NamedEntry, NamedState>.Order => Option<NamedChange>.None,
        }).Strict());

    public static IO<Seq<NamedChange>> Plan(RhinoDoc doc, Seq<NamedState> desired, Seq<NamedTable> prune) {
        Seq<NamedTable> tables = (desired.Map(static state => state.Table) + prune).Distinct().Strict();
        return (from held in NamedStates.Read(doc, tables)
                from steps in IO.lift(() => Planned(held, desired, prune))
                from resolved in steps.MapM(step => step switch {
                    RowPlan<NamedEntry, NamedState>.Create { Spec: var spec } => IO.pure(Some(Save(spec))),
                    RowPlan<NamedEntry, NamedState>.Change { Row: var row, Spec: var spec } => spec.Matches(doc, row).Map(same => same ? Option<NamedChange>.None : Some(Save(spec))),
                    RowPlan<NamedEntry, NamedState>.Remove { Row: var row } => IO.pure(Some(Delete(row))),
                    RowPlan<NamedEntry, NamedState>.Order => IO.pure(Option<NamedChange>.None),
                })
                select resolved.Choose(identity).Strict()).OnMainThread;
    }

    private static Fin<Seq<RowPlan<NamedEntry, NamedState>>> Planned(Seq<NamedEntry> held, Seq<NamedState> desired, Seq<NamedTable> prune)
        => map((held.ToLookup(static entry => entry.Table), desired.ToLookup(static state => state.Table)), (entries, states) =>
            toSeq(states.Select(static rows => rows.Key).Union(entries.Select(static rows => rows.Key)))
                .Traverse(table => RowPlan.Of(
                    toSeq(entries[table]), toSeq(states[table]), static entry => entry.Name, static state => (string)state.Name, table.Comparer,
                    Conversions.Present(prune.Exists(pruned => pruned == table), Prune.Delete)))
                .As()
                .Map(static plans => plans.Flatten().Strict()));
}

public sealed record NamedEvent(Option<NamedEntry> Before, Option<NamedEntry> After) {
    public static HostEvent<Seq<NamedEvent>> Changed(ReadModel<Seq<NamedEntry>> catalog, RhinoDoc doc)
        => catalog.Changed(doc).Choose(static change => Some(Between(change.Before, change.After)).Filter(static events => !events.IsEmpty));

    public static Seq<NamedEvent> Between(Seq<NamedEntry> before, Seq<NamedEntry> after)
        => (toSeq(before.LeftJoin(after, static held => held, static held => held, static (held, next) => new NamedEvent(held, Optional(next)), NamedEntry.Identity))
                .Filter(static change => change.Before.Map(static entry => entry.Name) != change.After.Map(static entry => entry.Name))
            + toSeq(after.Except(before, NamedEntry.Identity)).Map(static entry => new NamedEvent(None, entry))).Strict();
}

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class NamedTable(IEqualityComparer<string> comparer) {

    // --- [CONTRACT]

    public IEqualityComparer<string> Comparer => comparer;

    public virtual HostEvent<uint> Marks => DocumentEvents.PropertiesChanged.Marks();

    public abstract IO<Seq<NamedEntry>> Entries(RhinoDoc doc);

    public virtual IO<Seq<NamedEntry>> Entries(File3dm file) => IO.fail<Seq<NamedEntry>>(Fault.Of(RhinoReason.Unsupported, (Table: this, Source: typeof(File3dm))));

    protected internal abstract IO<NamedWrite> Rename(RhinoDoc doc, NamedEntry entry, StateName name);

    protected internal virtual IO<Unit> Rename(File3dm file, NamedEntry entry, StateName name) => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (Table: this, entry.Name)));

    protected internal abstract IO<NamedWrite> Delete(RhinoDoc doc, NamedEntry entry);

    protected internal virtual IO<Unit> Delete(File3dm file, NamedEntry entry) => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (Table: this, entry.Name)));

    protected internal abstract IO<NamedWrite> Hold(RhinoDoc doc, Option<Guid> viewport);

    protected internal virtual IO<DocumentHold> Hold(RhinoDoc doc, HoldScope scope)
        => Hold(doc, scope.Viewports.Bind(static viewports => viewports.Head)).Map(static write => new DocumentHold(write.Revert, write.Release));

    protected internal virtual Fin<Unit> Accepted(StateName entry) => unit;

    // --- [CAPABILITIES]

    public virtual Option<Func<RhinoDoc, NamedEntry, IO<Seq<Guid>>>> Members => None;

    public virtual Option<Func<RhinoDoc, Guid, IO<Option<NamedEntry>>>> Current => None;

    protected internal virtual Option<Func<RhinoDoc, NamedEntry, Transform, IO<NamedWrite>>> TransformEntry => None;

    protected internal virtual Option<Func<RhinoDoc, FilePath, Option<Seq<StateName>>, IO<NamedWrite>>> Import => None;

    protected internal virtual Option<Func<RhinoDoc, Seq<NamedEntry>, File3dm, IO<Unit>>> Archive => None;

    protected internal virtual bool Batches => true;

    protected internal virtual bool ImportBatches => true;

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

    internal IO<TRow> Found<TRow>(string entry, Func<Option<TRow>> find) => IO.lift(() => find().ToFin(Missing(entry)));

    internal Fin<T> Supported<T>(Option<T> operation, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        => operation.ToFin(Fault.Of(RhinoReason.Unsupported, (Table: this, member, line)));

    protected internal Fault<RhinoReason> Missing(string entry) => Fault.Of(RhinoReason.Missing, (Table: this, entry));

    // --- [RENAMES]

    protected static IO<NamedWrite> Reversible(RhinoDoc doc, NamedEntry entry, StateName name, Func<RhinoDoc, string, string, IO<Unit>> host)
        => UndoRecords.Write(
            doc,
            $"{nameof(Rename)} {entry.Name}",
            IO.pure((From: (string)name, To: entry.Name)),
            names => host(doc, names.From, names.To),
            (From: entry.Name, To: (string)name))
            .Map(static _ => NamedWrite.Undoable);

    // --- [EXCHANGE]

    protected internal IO<NamedWrite> Imported<T>(
        RhinoDoc doc, FilePath path, Option<Seq<StateName>> names, Func<File3dm, IEnumerable<T>> rows, Func<T, string> entry, Func<T, Transform, IO<NamedWrite>> write)
        => Archives.Use(new ArchiveSource.Located(path) { Filter = Some((File3dm.TableTypeFilter.Settings, File3dm.ObjectTypeFilter.None)) }, read =>
            from stored in IO.lift(() => Conversions.Rows(rows(read.Model)))
            let named = stored.ToLookup(entry, Comparer)
            from chosen in IO.lift(names.Match(Some: wanted => wanted.Traverse(held => toSeq(named[held]).Head.ToFin(Missing(held))).As(), None: () => stored))
            from scaling in Archives.Scaling(read.Model, doc)
            from written in NamedWrite.Sequence(chosen, row => write(row, scaling))
            select written);

    protected static IO<NamedWrite> Whole(Option<Seq<StateName>> names, IO<NamedWrite> import) => IO.lift(() => Fault.Unless(names.IsNone, RhinoReason.Unsupported, names)).Bind(_ => import);

    protected static Fin<double> Dilation(Transform xform)
        => Fault.Unless(
            xform.DecomposeSimilarity(out _, out double dilation, out _, RhinoMath.SqrtEpsilon) is not TransformSimilarityType.NotSimilarity,
            RhinoReason.Invalid,
            xform)
            .Map(_ => Math.Abs(dilation));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class NamedStates {

    // --- [READS]

    private static readonly Atom<(uint Document, ulong Run)> s_applied = Atom((Document: 0u, Run: 0UL));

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

    // --- [CHANGES]

    public static IO<Seq<Committed<Seq<NamedEvent>>>> Apply(TableSource source, Seq<NamedChange> changes) {
        Seq<NamedTable> tables = changes.Map(static change => change.Table).Distinct().Strict();
        IO<Seq<NamedEntry>> before = Read(source, tables).Bind(entries =>
            IO.lift(changes.FoldM(entries, static (held, change) => change.Projected(held)).As()).Map(_ => entries));
        return source switch {
            RhinoDoc doc => before.Bind(entries => Applied(doc, tables, changes, entries)
                .Ensuring(s_applied.SwapIO(held => (doc.RuntimeSerialNumber, held.Run + 1)))).OnMainThread,
            File3dm file => from entries in before
                            from writes in IO.lift(changes
                                .Traverse(static change => change.Filed.ToFin(Fault.Of(RhinoReason.Unsupported, (change.Label, Source: typeof(File3dm)))))
                                .As())
                            from written in writes.MapM(write => write(file))
                            from after in Read(file, tables)
                            select Seq(new Committed<Seq<NamedEvent>>(NamedEvent.Between(entries, after), new Recording.Unrecorded())),
        };
    }

    private static IO<Seq<Committed<Seq<NamedEvent>>>> Applied(RhinoDoc doc, Seq<NamedTable> tables, Seq<NamedChange> changes, Seq<NamedEntry> entries)
        => IO.env.Bind(scope => toSeq(changes.Segment(static (current, previous, _) => !current.Batches || !previous.Batches))
            .Map(static rows => toSeq(rows).Strict())
            .FoldM(
                (Held: entries, Committed: Seq<Committed<Seq<NamedEvent>>>(), Writes: Seq<NamedWrite>()),
                (state, segment) => NamedWrite.All(state.Writes).OrUndo(AppliedSegment(doc, tables, scope, state, segment)))
            .Bind(static state => NamedWrite.All(state.Writes).Release.Map(_ => state.Committed))
            .Uninterrupted);

    private static IO<(Seq<NamedEntry> Held, Seq<Committed<Seq<NamedEvent>>> Committed, Seq<NamedWrite> Writes)> AppliedSegment(
        RhinoDoc doc, Seq<NamedTable> tables, EnvIO scope, (Seq<NamedEntry> Held, Seq<Committed<Seq<NamedEvent>>> Committed, Seq<NamedWrite> Writes) state,
        Seq<NamedChange> segment)
        => from ran in Recorded(doc, segment, NamedWrite.Sequence(segment, change => change.Run(doc)).Scoped(Some(scope)))
           let step = NamedWrite.All([ran.Value, .. ran.Recording switch {
               Recording.Own own => Seq(new NamedWrite(Rollback(doc, own.SerialNumber))),
               Recording.Joined or Recording.Empty or Recording.Unrecorded => Seq<NamedWrite>(),
           }])
           from after in step.OrUndo(Read(doc, tables).Scoped(Some(scope)))
           select (
               Held: after,
               Committed: state.Committed.Add(new Committed<Seq<NamedEvent>>(NamedEvent.Between(state.Held, after), ran.Recording)),
               Writes: state.Writes.Add(step));

    private static IO<Committed<T>> Recorded<T>(RhinoDoc doc, Seq<NamedChange> segment, IO<T> body)
        => iff(
                segment.ForAll(static change => change.Batches),
                Commits.Commit(
                    doc,
                    string.Join(", ", segment.Map(static change => change.Label)),
                    body,
                    Some(segment.Exists(static change => change.Redraws) ? (Redraw)new Redraw.AllViews(Deferred: true) : new Redraw.Silent())),
                from next in IO.lift(() => doc.NextUndoRecordSerialNumber)
                from ran in body
                from history in UndoRecords.Read(doc)
                from recording in IO.lift(() => history.Undoable.Head.Map(static entry => entry.SerialNumber).Filter(serial => serial >= next).Match<Recording>(
                    Some: static serial => new Recording.Own(serial),
                    None: () => (doc.UndoRecordingEnabled, doc.UndoRecordingIsActive) switch {
                        (false, _) => new Recording.Unrecorded(),
                        (true, true) => new Recording.Joined(),
                        (true, false) => new Recording.Empty(),
                    }))
                select new Committed<T>(ran, recording))
            .As();

    private static IO<Unit> Rollback(RhinoDoc doc, uint serial)
        => from history in UndoRecords.Read(doc)
           let top = history.Undoable.Head.Map(static entry => entry.SerialNumber)
           from owned in IO.lift(Fault.Unless(top == Some(serial), RhinoReason.Mismatched, (Expected: serial, Found: top)))
           from reverted in UndoRecords.Undo(doc, serial)
           select reverted;

    // --- [HOLDS]

    public static IO<T> Held<T>(RhinoDoc doc, Seq<NamedTable> tables, IO<T> body, Option<Guid> viewport = default)
        => Held(doc, tables, new HoldScope(viewport.Map(static id => Seq(id))), body);

    public static IO<T> Held<T>(RhinoDoc doc, Seq<NamedTable> tables, HoldScope scope, IO<T> body)
        => DocumentHold.Run(
                doc,
                scope,
                IO.env.Bind(env => tables.Distinct().FoldM(DocumentHold.Empty, (held, table) => table.Hold(doc, scope).Scoped(Some(env))
                        .Catch(error => Calls.Each(Seq(held.Revert, held.Release)).Map(unit)
                            .MapFail(failure => Error.Many(Seq(error, failure))) >> IO.fail<DocumentHold>(error))
                        .As().Map(held.Combine))
                    .Uninterrupted),
                body)
            .OnMainThread;

    // --- [EXCHANGE]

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
                        >> rows.MapM(row => row.Archive(doc, row.Entries, archive))).OnMainThread
                    >> IO.liftAsync(env => Task.Run(() => Archives.Write(archive, path).RunAsync(env).AsTask(), env.Token)))
                .Bracket());
}
