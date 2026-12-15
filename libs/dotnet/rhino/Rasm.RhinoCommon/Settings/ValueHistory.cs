using NodaTime;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rhino;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Settings;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record HistoryLimits(int Capacity, NodaTime.Duration Window) {
    public static HistoryLimits Default { get; } = new(10, NodaTime.Duration.FromSeconds(5));
}

public sealed record HistoryEntry(long Serial, ValueDiff Diff, Instant At);

public sealed record ValueHistory(Seq<HistoryEntry> Done, Seq<HistoryEntry> Undone) {

    // --- [TRANSITIONS]

    public static ValueHistory Initial { get; } = new([], []);

    internal ValueHistory Swapped => new(Undone, Done);

    private long Next => (Done + Undone).Map(static entry => entry.Serial + 1L).Max(0L);

    public ValueHistory Committed(ValueDiff diff, Instant at, HistoryLimits limits)
        => diff.Changes.IsEmpty
            ? this
            : new ValueHistory(
                Done.Head
                    .Filter(head => Undone.IsEmpty && head.Diff.Changes.EqualsKeys(diff.Changes) && at >= head.At && at - head.At < limits.Window)
                    .Match(
                        Some: head => Seq(head with { Diff = head.Diff.Then(diff), At = at }).Filter(static entry => !entry.Diff.Changes.IsEmpty) + Done.Tail,
                        None: () => new HistoryEntry(Next, diff, at).Cons(Done))
                    .Take(limits.Capacity),
                []);

    public ValueHistory Undo(long serial)
        => Done.Head.Filter(entry => entry.Serial == serial).Match(Some: entry => new ValueHistory(Done.Tail, entry.Cons(Undone)), None: () => this);

    public ValueHistory Redo(long serial) => Swapped.Undo(serial).Swapped;

    public ValueHistory Followed(ValueDiff taken)
        => (Undone.Head.Filter(entry => entry.Diff == taken).Map(entry => Redo(entry.Serial))
            | Done.Head.Filter(entry => entry.Diff == taken.Inverse()).Map(entry => Undo(entry.Serial))).IfNone(this);

    public Option<ValueSet> Toward(long serial)
        => Done.Find(entry => entry.Serial == serial)
            .Map(_ => Done.TakeWhile(entry => entry.Serial >= serial).Fold(ValueDiff.Unchanged, static (later, entry) => entry.Diff.Then(later)).Before());
}

public closed record HistoryScope {
    public sealed record ApplicationScope(Atom<HashMap<Guid, ValueHistory>> Registry) : HistoryScope;

    public sealed record DocumentScope(RhinoDoc Doc, Option<Redraw> Redraw = default) : HistoryScope;

    public IO<Atom<HashMap<Guid, ValueHistory>>> Histories
        => this switch {
            ApplicationScope { Registry: var registry } => IO.pure(registry),
            DocumentScope { Doc: var doc } => Of(doc),
        };

    internal static IO<Atom<HashMap<Guid, ValueHistory>>> Of(RhinoDoc doc)
        => IO.lift(() => doc.RuntimeData.GetValue(typeof(ValueHistory), static _ => Atom(HashMap<Guid, ValueHistory>())));
}

public sealed record HistoryFrame(HistoryLimits Limits, IO<Instant> Now)
    : ArchiveFrame<HashMap<Guid, ValueHistory>>(
        0x4849_5354u, DictionaryCodec<HashMap<Guid, ValueHistory>>.Json(nameof(ValueHistory), 2), HashMap<Guid, ValueHistory>(), Histories, Restored) {

    // --- [STATE]

    public Atom<HashMap<Guid, ValueHistory>> Registry { get; } = Atom(HashMap<Guid, ValueHistory>());

    // --- [ARCHIVES]

    private static IO<HashMap<Guid, ValueHistory>> Histories(RhinoDoc doc, FileWriteOptions options)
        => options.WriteAsTemplate switch {
            true => IO.pure(HashMap<Guid, ValueHistory>()),
            false => HistoryScope.Of(doc).Bind(static registry => registry.ValueIO),
        };

    private static IO<Unit> Restored(RhinoDoc doc, HashMap<Guid, ValueHistory> histories)
        => HistoryScope.Of(doc).Bind(registry => registry.SwapIO(held => histories + held)).Map(unit);
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed record HistoryBinding(Guid Id, string Caption, BindingGroup Group, HistoryScope Scope, HistoryLimits Limits, IO<Instant> Now) {

    // --- [READS]

    public IO<ValueHistory> History
        => from histories in Scope.Histories
           from held in histories.ValueIO
           select held.Find(Id).IfNone(ValueHistory.Initial);

    // --- [WRITES]

    public IO<ValueDiff> Commit(ValueSet incoming, HashSet<EntryKey> locks) => Written(incoming, locks).Bind(Commit);

    public IO<ValueDiff> Commit(ValueDiff diff)
        => from at in Now
           from recorded in Updated(history => history.Committed(diff, at, Limits))
           select diff;

    public IO<Unit> Clear
        => from histories in Scope.Histories
           from cleared in histories.SwapIO(held => held.Remove(Id))
           select unit;

    private IO<ValueDiff> Written(ValueSet target, HashSet<EntryKey> locks)
        => Scope switch {
            HistoryScope.ApplicationScope => Group.Apply(target, locks),
            HistoryScope.DocumentScope { Doc: var doc, Redraw: var redraw } => Commits.Commit(
                    doc,
                    Caption,
                    from diff in Group.Apply(target, locks)
                    let recording = doc.UndoRecordingIsActive
                    from registered in when(recording && !diff.Changes.IsEmpty,
                        UndoRecords.Register(doc, Caption, Updated(history => history.Followed(diff.Inverse())), Updated(history => history.Followed(diff)))).As()
                    select diff,
                    redraw)
                .Map(static committed => committed.Value),
        };

    private IO<Unit> Updated(Func<ValueHistory, ValueHistory> step)
        => from histories in Scope.Histories
           from swapped in histories.SwapIO(held => held.AddOrUpdate(Id, step, () => step(ValueHistory.Initial)))
           select unit;

    // --- [STEPS]

    public IO<ValueDiff> Undo => Stepped(identity, static diff => diff.Inverse());

    public IO<ValueDiff> Redo => Stepped(static history => history.Swapped, identity);

    private IO<ValueDiff> Stepped(Func<ValueHistory, ValueHistory> view, Func<ValueDiff, ValueDiff> target)
        => Taken(history => view(history).Done.Head, entry =>
            from diff in Written(target(entry.Diff).After(), [])
            from moved in Updated(held => view(view(held).Undo(entry.Serial)))
            select diff);

    public IO<ValueDiff> Restore(long serial)
        => from history in History
           from target in IO.lift(Conversions.Required(history.Toward(serial)))
           from diff in Commit(target, [])
           select diff;

    public IO<ValueDiff> Revert(EntryKey key)
        => Taken(
            history => history.Done.Find(entry => entry.Diff.Changes.ContainsKey(key)),
            entry => Commit(entry.Diff.Before().Scoped(Some(IterableNE.singleton(key))), []));

    private IO<ValueDiff> Taken(Func<ValueHistory, Option<HistoryEntry>> entry, Func<HistoryEntry, IO<ValueDiff>> step)
        => History.Bind(history => entry(history).Match(Some: step, None: static () => IO.pure(ValueDiff.Unchanged)));
}
