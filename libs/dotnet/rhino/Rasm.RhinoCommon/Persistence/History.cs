using NodaTime;
using Rasm.RhinoCommon.Document;
using Rasm.RhinoCommon.PlugIns;
using Rhino;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Persistence;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record HistoryLimits(int Capacity, NodaTime.Duration Window) {
    public static HistoryLimits Default { get; } = new(10, NodaTime.Duration.FromSeconds(5));
}

public sealed record HistoryEntry(long Serial, ValueDiff Diff, Instant At);

public sealed record ValueHistory(Seq<HistoryEntry> Done, Seq<HistoryEntry> Undone) {

    // --- [TRANSITIONS]

    public static ValueHistory Initial { get; } = new([], []);

    internal ValueHistory Swapped => new(Undone, Done);

    private long Next => (Done + Undone).Fold(0L, static (next, entry) => Math.Max(next, entry.Serial + 1L));

    public ValueHistory Committed(ValueDiff diff, Instant at, HistoryLimits limits)
        => diff.Changes.IsEmpty ? this : Done.Head
            .Filter(head => Undone.IsEmpty && head.Diff.Changes.EqualsKeys(diff.Changes) && at >= head.At && at - head.At < limits.Window)
            .Match(
                Some: head => Seq(head with { Diff = head.Diff.Then(diff), At = at }).Filter(static entry => !entry.Diff.Changes.IsEmpty) + Done.Tail,
                None: () => new HistoryEntry(Next, diff, at).Cons(Done)) switch {
                    var done => new ValueHistory(done.Take(limits.Capacity), []),
                };

    public ValueHistory Undo(long serial)
        => Done.Head.Filter(entry => entry.Serial == serial).Match(Some: entry => new ValueHistory(Done.Tail, entry.Cons(Undone)), None: () => this);

    public ValueHistory Redo(long serial) => Swapped.Undo(serial).Swapped;

    public ValueHistory Followed(ValueDiff taken)
        => (Undone.Head.Filter(entry => entry.Diff == taken).Map(entry => Redo(entry.Serial))
            | Done.Head.Filter(entry => entry.Diff == taken.Inverse()).Map(entry => Undo(entry.Serial))).IfNone(this);

    public Option<ValueSet> Toward(long serial)
        => Done.Find(entry => entry.Serial == serial)
            .Map(_ => Done.TakeWhile(entry => entry.Serial >= serial).Fold(ValueDiff.Unchanged, static (later, entry) => entry.Diff.Then(later)).Inverse().After());
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record HistoryScope {
    public IO<Atom<HashMap<Guid, ValueHistory>>> Histories
        => Switch(applicationScope: static scope => IO.pure(scope.Registry), documentScope: static scope => Of(scope.Doc));

    internal static IO<Atom<HashMap<Guid, ValueHistory>>> Of(RhinoDoc doc)
        => IO.lift(() => doc.RuntimeData.GetValue(typeof(ValueHistory), static _ => Atom(HashMap<Guid, ValueHistory>())));

    public sealed record ApplicationScope(Atom<HashMap<Guid, ValueHistory>> Registry) : HistoryScope;
    public sealed record DocumentScope(RhinoDoc Doc, RedrawPolicy Redraw) : HistoryScope;
}

public sealed record HistoryFrame(HistoryLimits Limits, TimeProvider Clock)
    : ArchiveFrame<HashMap<Guid, ValueHistory>>(0x4849_5354u, ArchivableDictionaries.Json<HashMap<Guid, ValueHistory>>(nameof(ValueHistory), 2), HashMap<Guid, ValueHistory>(), Histories, Restored) {

    // --- [STATE]

    public Atom<HashMap<Guid, ValueHistory>> Registry { get; } = Atom(HashMap<Guid, ValueHistory>());

    // --- [ARCHIVES]

    private static IO<HashMap<Guid, ValueHistory>> Histories(RhinoDoc doc, FileWriteOptions options)
        => options.WriteAsTemplate ? IO.pure(HashMap<Guid, ValueHistory>()) : HistoryScope.Of(doc).Bind(static registry => registry.ValueIO);

    private static IO<Unit> Restored(RhinoDoc doc, HashMap<Guid, ValueHistory> histories)
        => HistoryScope.Of(doc).Bind(registry => registry.SwapIO(held => histories + held)).Map(unit);
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed record HistoryBinding(Guid Id, string Caption, BindingGroup Group, HistoryScope Scope, HistoryLimits Limits, TimeProvider Clock) {

    // --- [READS]

    public IO<ValueHistory> History
        => from histories in Scope.Histories
           from held in histories.ValueIO
           select held.Find(Id).IfNone(ValueHistory.Initial);

    // --- [WRITES]

    public IO<ValueDiff> Commit(ValueSet incoming, HashSet<EntryKey> locks) => Written(incoming, locks).Bind(Commit);

    public IO<ValueDiff> Commit(ValueDiff diff)
        => from at in IO.lift(Clock.GetCurrentInstant)
           from recorded in Updated(history => history.Committed(diff, at, Limits))
           select diff;

    public IO<Unit> Clear
        => from histories in Scope.Histories
           from cleared in histories.SwapIO(held => held.Remove(Id))
           select unit;

    private IO<ValueDiff> Written(ValueSet target, HashSet<EntryKey> locks)
        => Scope.Switch(
            (Binding: this, Applied: Group.Apply(target, locks)),
            applicationScope: static (state, _) => state.Applied,
            documentScope: static (state, scope) =>
                Commits.Commit(scope.Doc, state.Binding.Caption, scope.Redraw,
                        from diff in state.Applied
                        let recording = scope.Doc.UndoRecordingIsActive
                        from registered in when(recording && !diff.Changes.IsEmpty,
                            Commits.Register(scope.Doc, state.Binding.Caption,
                                state.Binding.Updated(history => history.Followed(diff.Inverse())), state.Binding.Updated(history => history.Followed(diff)))).As()
                        select diff)
                    .Map(static committed => committed.Value));

    private IO<Unit> Updated(Func<ValueHistory, ValueHistory> step)
        => from histories in Scope.Histories
           from swapped in histories.SwapIO(held => held.AddOrUpdate(Id, step(held.Find(Id).IfNone(ValueHistory.Initial))))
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
            entry => Commit(entry.Diff.Inverse().After().Scoped(Some(IterableNE.singleton(key))), []));

    private IO<ValueDiff> Taken(Func<ValueHistory, Option<HistoryEntry>> entry, Func<HistoryEntry, IO<ValueDiff>> step)
        => History.Bind(history => entry(history).Match(Some: step, None: static () => IO.pure(ValueDiff.Unchanged)));
}
