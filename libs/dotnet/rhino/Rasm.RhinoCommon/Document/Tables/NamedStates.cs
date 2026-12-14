using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Persistence;
using Rhino;
using Rhino.Commands;
using Rhino.FileIO;
using SuperLinq;

namespace Rasm.RhinoCommon.Document.Tables;

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<string>(SkipIParsable = true)]
[ValidationError<Fault<RhinoReason>>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class StateName {
    public static Fin<StateName> Validated(string value) => TryCreate(value, out StateName? name, out Fault<RhinoReason>? fault) ? name : fault;

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref string value)
        => validationError = value.Length > 0 ? null : Fault.Of(RhinoReason.Invalid, value);
}

public sealed record NamedWrite(IO<Unit> Revert, IO<Unit> Release) {
    public NamedWrite(IO<Unit> revert) : this(revert, IO.pure(unit)) { }

    public static NamedWrite Undoable { get; } = new(IO.pure(unit));

    internal static NamedWrite All(Seq<NamedWrite> writes)
        => new(Products.Each(writes.Rev().Map(static write => write.Revert)).Map(unit), Products.Each(writes.Map(static write => write.Release)).Map(unit));

    internal static IO<Unit> Undone(Seq<NamedWrite> writes) {
        NamedWrite all = All(writes);
        return Products.Each(Seq(all.Revert, all.Release)).Map(unit);
    }

    internal IO<T> OrUndo<T>(IO<T> body) => body.Catch(error => Undone([this]) >> IO.fail<T>(error)).As();
}

public sealed record NamedEntry(NamedTable Table, string Name, Option<Guid> Id);

public abstract record NamedState(NamedTable Table, StateName Name) {
    internal abstract IO<NamedWrite> Save(RhinoDoc doc);
}

public abstract record NamedRestore(NamedTable Table, StateName Name) {
    internal abstract IO<NamedWrite> Restore(RhinoDoc doc);
}

internal sealed record NamedJournal(Seq<NamedWrite> Writes, Seq<uint> Records);

public sealed class NamedChange {

    // --- [CHANGES]

    private readonly bool _redraws;
    private readonly Func<Seq<NamedEntry>, Fin<Seq<NamedEntry>>> _projected;
    private readonly Func<RhinoDoc, IO<NamedWrite>> _run;

    private NamedChange(
        NamedTable table, string subject, Func<Seq<NamedEntry>, Fin<Seq<NamedEntry>>> projected, Func<RhinoDoc, IO<NamedWrite>> run, bool redraws = false, bool import = false, [CallerMemberName] string action = "")
        => (Table, Label, _projected, _run, _redraws, Imports) = (table, $"{action} {subject}", projected, run, redraws, import);

    public NamedTable Table { get; }

    public string Label { get; }

    private bool Imports { get; }

    private bool Batches => Imports ? Table.ImportBatches : Table.Batches();

    public static NamedChange Save(NamedState state)
        => new(state.Table, state.Name, entries => state.Table.Accepted(state.Name).Map(_ => state.Table.Including(entries, state.Name)), state.Save);

    public static NamedChange Restore(NamedRestore target)
        => new(target.Table, target.Name, entries => target.Table.Present(entries, target.Name).Map(_ => entries), target.Restore, redraws: true);

    public static NamedChange Rename(NamedEntry entry, StateName name)
        => new(entry.Table, entry.Name, entries => entry.Table.Renamed(entries, entry.Name, name), doc => entry.Table.Rename(doc, entry, name));

    public static NamedChange Delete(NamedEntry entry)
        => new(entry.Table, entry.Name, entries => entry.Table.Present(entries, entry.Name).Map(found => entries.Filter(held => held != found)), doc => entry.Table.Delete(doc, entry));

    public static NamedChange Transform(NamedEntry entry, Transform transform)
        => new(
            entry.Table, entry.Name,
            entries => (entry.Table.Present(entries, entry.Name), entry.Table.Supported(entry.Table.TransformEntry)).Apply((_, _) => entries).As(),
            doc => IO.lift(() => entry.Table.Supported(entry.Table.TransformEntry)).Bind(write => write(doc, entry, transform)),
            redraws: true);

    public static NamedChange Import(NamedTable table, InputPath path, Option<Seq<StateName>> names)
        => new(
            table, table.ToString(),
            entries => table.Supported(table.Import).Map(_ => names.IfNone([]).Fold(entries, (held, name) => table.Including(held, name))),
            doc => IO.lift(() => table.Supported(table.Import)).Bind(write => write(doc, path, names)), import: true);

    // --- [PLANNING]

    public static Fin<Seq<NamedChange>> Plan(Seq<NamedEntry> held, Seq<NamedState> desired, Seq<NamedTable> prune) {
        ILookup<NamedTable, NamedEntry> entries = held.ToLookup(static entry => entry.Table);
        ILookup<NamedTable, NamedState> states = desired.ToLookup(static state => state.Table);
        return toSeq(states.Select(static group => group.Key).Union(entries.Select(static group => group.Key)))
            .Traverse(table => Rows.Plan(
                toSeq(entries[table]), toSeq(states[table]),
                static entry => entry.Name, static state => (string)state.Name, table.Comparer, prune.Exists(held => held == table) ? Prune.Delete : Prune.Keep))
            .As()
            .Map(static plans => plans.Flatten().Choose(static step => step.Wanted.Map(static state => Save(state)) || step.Existing.Map(static entry => Delete(entry))));
    }

    // --- [APPLICATION]

    public static IO<Seq<Committed<Seq<NamedEvent>>>> Apply(RhinoDoc doc, Seq<NamedTable> tables, Seq<NamedChange> changes)
        => from held in NamedTable.Read(doc, tables)
           from valid in IO.lift(changes.Fold(Fin.Succ(held), static (entries, change) => entries.Bind(change._projected)))
           from journal in atomIO(new NamedJournal([], []))
           from applied in toSeq(changes.Segment(static (current, previous, _) => !current.Batches || !previous.Batches))
               .FoldM((Held: held, Committed: Seq<Committed<Seq<NamedEvent>>>()), (state, segment) =>
                   Applied(doc, tables, toSeq(segment), journal, state.Held).Map(step => (step.After, state.Committed.Add(step.Committed)))).As()
               .Catch(error => Reverted(doc, journal) >> IO.fail<(Seq<NamedEntry> Held, Seq<Committed<Seq<NamedEvent>>> Committed)>(error))
               .Finally(IO.lift(() => NamedWrite.All(journal.Value.Writes)).Bind(static writes => writes.Release))
           select applied.Committed;

    private static IO<(Seq<NamedEntry> After, Committed<Seq<NamedEvent>> Committed)> Applied(
        RhinoDoc doc, Seq<NamedTable> tables, Seq<NamedChange> segment, Atom<NamedJournal> journal, Seq<NamedEntry> before)
        => from record in Recorded(
               doc, segment,
               segment.TraverseM(change => change._run(doc).Bind(write => IO.lift(() => journal.Swap(held => held with { Writes = held.Writes.Add(write) })))).As())
           from noted in IO.lift(() => journal.Swap(held => held with { Records = held.Records + record.ToSeq() }))
           from after in NamedTable.Read(doc, tables)
           select (after, new Committed<Seq<NamedEvent>>(NamedEvent.Between(before, after), record));

    private static IO<Option<uint>> Recorded<T>(RhinoDoc doc, Seq<NamedChange> segment, IO<T> body)
        => segment.ForAll(static change => change.Batches)
            ? Commits.Commit(
                    doc,
                    string.Join(", ", segment.Map(static change => change.Label)),
                    segment.Exists(static change => change._redraws) ? new RedrawPolicy.AllViews(Deferred: true) : new RedrawPolicy.Silent(),
                    body)
                .Map(static committed => committed.Record)
            : from next in IO.lift(() => doc.NextUndoRecordSerialNumber)
              from ran in body
              from record in IO.lift(() => Commits.Latest(doc).Filter(serial => serial >= next))
              select record;

    private static IO<Seq<Unit>> Reverted(RhinoDoc doc, Atom<NamedJournal> journal)
        => Products.Each(Seq(
            IO.lift(() => NamedWrite.All(journal.Value.Writes)).Bind(static writes => writes.Revert),
            IO.lift(() => journal.Value.Records).Bind(records => records.TraverseM(_ => Commits.Step(doc, doc.Undo)).As()).Map(unit)));
}

public sealed record NamedEvent(Option<NamedEntry> Before, Option<NamedEntry> After) {
    public static HostEvent<Seq<NamedEvent>> Changed(ReadModel<Seq<NamedEntry>> catalog, RhinoDoc doc)
        => catalog.Changed(doc).Choose(static pair => Some(Between(pair.Before, pair.After)).Filter(static events => !events.IsEmpty));

    public static Seq<NamedEvent> Between(Seq<NamedEntry> before, Seq<NamedEntry> after) {
        Func<NamedEntry, Option<NamedEntry>> prior = Paired(before);
        Func<NamedEntry, Option<NamedEntry>> next = Paired(after);
        return (before.Map(entry => new NamedEvent(entry, next(entry))).Filter(static change => change.Before.Map(static entry => entry.Name) != change.After.Map(static entry => entry.Name))
            + after.Filter(entry => prior(entry).IsNone).Map(static entry => new NamedEvent(None, entry))).Strict();
    }

    private static Func<NamedEntry, Option<NamedEntry>> Paired(Seq<NamedEntry> entries) {
        ILookup<(NamedTable Table, Option<Guid> Id), NamedEntry> byId = entries.ToLookup(static entry => (entry.Table, entry.Id));
        ILookup<NamedTable, ILookup<string, NamedEntry>> byName = entries.GroupBy(static entry => entry.Table)
            .ToLookup(static rows => rows.Key, static rows => rows.ToLookup(static entry => entry.Name, rows.Key.Comparer));
        return entry => toSeq(entry.Id.IsSome ? byId[(entry.Table, entry.Id)] : byName[entry.Table].SelectMany(rows => rows[entry.Name])).Head;
    }
}

// --- [TABLES] --------------------------------------------------------------------------

public sealed class NamedTable(string name, IEqualityComparer<string> comparer) {

    // --- [CAPABILITIES]

    private static HostEvent<Option<uint>> DocumentProperties { get; } =
        ReadModel.Marks(Documents.PropertiesChanged.Documents());

    public IEqualityComparer<string> Comparer => comparer;

    internal Func<bool> Batches { get; init; } = static () => true;

    internal bool ImportBatches { get; init; } = true;

    public Seq<HostEvent<Option<uint>>> Marks { get; init; } = [DocumentProperties];

    public required Func<RhinoDoc, IO<Seq<NamedEntry>>> Entries { get; init; }

    public required Func<RhinoDoc, NamedEntry, StateName, IO<NamedWrite>> Rename { get; init; }

    public required Func<RhinoDoc, NamedEntry, IO<NamedWrite>> Delete { get; init; }

    public required Func<RhinoDoc, Option<Guid>, IO<NamedWrite>> Hold { get; init; }

    public Option<Func<StateName, Fin<Unit>>> Accepts { get; init; }

    public Option<Func<RhinoDoc, NamedEntry, Transform, IO<NamedWrite>>> TransformEntry { get; init; }

    public Option<Func<RhinoDoc, InputPath, Option<Seq<StateName>>, IO<NamedWrite>>> Import { get; init; }

    public Option<Func<RhinoDoc, Seq<NamedEntry>, File3dm, IO<Unit>>> Archive { get; init; }

    public Option<Func<RhinoDoc, NamedEntry, IO<Seq<Guid>>>> Members { get; init; }

    public Option<Func<RhinoDoc, Guid, IO<Option<NamedEntry>>>> Current { get; init; }

    public override string ToString() => name;

    // --- [ROWS]

    public Option<NamedEntry> Find(Seq<NamedEntry> entries, string entry)
        => entries.Find(held => held.Table == this && Comparer.Equals(held.Name, entry));

    internal Seq<NamedEntry> Including(Seq<NamedEntry> entries, string entry)
        => Find(entries, entry).IsSome ? entries : entries.Add(new NamedEntry(this, entry, None));

    internal Fin<NamedEntry> Present(Seq<NamedEntry> entries, string entry)
        => Find(entries, entry).ToFin(Missing(entry));

    internal Fin<Seq<NamedEntry>> Renamed(Seq<NamedEntry> entries, string entry, StateName next)
        => from found in Present(entries, entry)
           from accepted in Accepted(next)
           from free in Fault.Unless(Find(entries, next).ForAll(taken => taken == found), RhinoReason.Taken, (string)next)
           select entries.Map(held => held == found ? held with { Name = next } : held);

    internal IO<TRow> Found<TRow>(string entry, Func<Option<TRow>> find)
        => IO.lift(() => find().ToFin(Missing(entry)));

    internal Fin<Unit> Accepted(StateName entry)
        => Accepts.Map(accepts => accepts(entry)).IfNone(unit);

    internal Fin<T> Supported<T>(Option<T> operation, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        => operation.ToFin(Fault.Of(RhinoReason.Unsupported, (this, member, line)));

    internal Fault<RhinoReason> Missing(string entry)
        => Fault.Of(RhinoReason.Missing, (this, entry));

    public static IO<Seq<NamedEntry>> Read(RhinoDoc doc, Seq<NamedTable> tables)
        => tables.TraverseM(table => table.Entries(doc)).As().Map(static entries => entries.Flatten());

    public static ReadModel<Seq<NamedEntry>> Catalog(Seq<NamedTable> tables)
        => new(
            toSeq(tables.Bind(static table => table.Marks).Distinct())
            + Seq(
                ReadModel.Marks(Subscriptions.On<UndoRedoEventArgs>(static h => Command.UndoRedo += h, static h => Command.UndoRedo -= h).Documents(static args => args.DocumentSerialNumber)),
                ReadModel.Marks(Subscriptions.Watched<DocumentOpenEventArgs>(static (watcher, h) => watcher.EndOpenDocument += h).Documents())),
            doc => Read(doc, tables));

    // --- [HOLDS]

    public static IO<T> Within<T>(RhinoDoc doc, Seq<NamedTable> tables, Option<Guid> viewport, IO<T> body)
        => tables.FoldM(NamedWrite.Undoable, (held, table) => held.OrUndo(table.Hold(doc, viewport)).Map(write => NamedWrite.All([held, write]))).As()
            .Bind(held => body.Finally(NamedWrite.Undone([held])));

    // --- [RENAMES]

    internal static Func<RhinoDoc, NamedEntry, StateName, IO<NamedWrite>> Renaming(Func<RhinoDoc, string, string, IO<Unit>> host)
        => (doc, entry, name) => Commits.Undoable(
                doc, $"{nameof(Rename)} {entry.Name}", IO.pure((From: (string)name, To: entry.Name)), names => host(doc, names.From, names.To), (From: entry.Name, To: (string)name))
            .Map(static _ => NamedWrite.Undoable);

    // --- [EXCHANGE]

    public static IO<Unit> Export(RhinoDoc doc, Seq<NamedEntry> entries, OutputPath path)
        => IO.lift(() => toSeq(entries.GroupBy(static entry => entry.Table))
            .Traverse(static held => held.Key.Supported(held.Key.Archive).Map(archive => (Archive: archive, Entries: toSeq(held))))
            .As()).Bind(rows => (from archive in use(static () => new File3dm())
                                 from units in IO.lift(() => { archive.Settings.ModelUnits = doc.ModelUnits; })
                                 from archived in rows.TraverseM(row => row.Archive(doc, row.Entries, archive)).As()
                                 from persisted in Archives.Persist(archive, path, new File3dmWriteOptions())
                                 select unit).Bracket());

    internal IO<NamedWrite> Imported<T>(
        RhinoDoc doc, InputPath path, Option<Seq<StateName>> names, Func<File3dm, IEnumerable<T>> rows, Func<T, string> entry, Func<T, Transform, IO<NamedWrite>> write)
        => Archives.Read(new ArchiveSource.Located(path, File3dm.TableTypeFilter.Settings, File3dm.ObjectTypeFilter.None), read =>
            from stored in IO.lift(() => Conversions.Rows(rows(read.Model)))
            from chosen in IO.lift(names.Match(
                Some: wanted => Chosen(stored.ToLookup(entry, Comparer), wanted),
                None: () => stored))
            from scaling in Archives.Scaling(read.Model, doc)
            from written in chosen.TraverseM(row => write(row, scaling)).As()
            select NamedWrite.All(written));

    private Fin<Seq<T>> Chosen<T>(ILookup<string, T> stored, Seq<StateName> wanted)
        => wanted.Traverse(held => toSeq(stored[held]).Head.ToFin(Missing(held))).As();

    internal static Func<RhinoDoc, InputPath, Option<Seq<StateName>>, IO<NamedWrite>> Whole(Func<RhinoDoc, InputPath, IO<NamedWrite>> import)
        => (doc, path, names) => IO.lift(() => Fault.Unless(names.IsNone, RhinoReason.Unsupported, names)).Bind(_ => import(doc, path));

    internal static Fin<double> Dilation(Transform xform)
        => Fault.Unless(xform.DecomposeSimilarity(out _, out double dilation, out _, RhinoMath.SqrtEpsilon) is not TransformSimilarityType.NotSimilarity, RhinoReason.Invalid, xform)
            .Map(_ => Math.Abs(dilation));
}
