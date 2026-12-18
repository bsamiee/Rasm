using System.Runtime.CompilerServices;
using Microsoft.VisualStudio.Threading;
using NodaTime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.Traversals;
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

    public ValueHistory Committed(ValueDiff diff, Instant at, HistoryLimits limits) {
        return diff.Changes.IsEmpty ? this : new ValueHistory(Done.Head.Filter(Continues)
            .Match(Some: Merge, None: Append).Take(limits.Capacity), []);

        bool Continues(HistoryEntry head)
            => Undone.IsEmpty && at >= head.At && at - head.At < limits.Window
                && head.Diff.Changes.EqualsKeys(diff.Changes) && head.Diff.After() == diff.Before();

        Seq<HistoryEntry> Merge(HistoryEntry head)
            => head.Diff.Then(diff) switch {
                { Changes.IsEmpty: true } => Done.Tail,
                var merged => (head with { Diff = merged, At = at }).Cons(Done.Tail),
            };

        Seq<HistoryEntry> Append() => new HistoryEntry((Undone.Last || Done.Head).Map(static entry => entry.Serial + 1L).IfNone(0L), diff, at).Cons(Done);
    }

    public ValueHistory Undo(long serial) => Done.Head.Filter(entry => entry.Serial == serial).Match(Some: entry => new ValueHistory(Done.Tail, entry.Cons(Undone)), None: () => this);

    public ValueHistory Redo(long serial) => Swapped.Undo(serial).Swapped;

    public ValueHistory Followed(ValueDiff taken)
        => (Undone.Head.Filter(entry => entry.Diff == taken).Map(entry => Redo(entry.Serial))
            | Done.Head.Filter(entry => entry.Diff == taken.Inverse()).Map(entry => Undo(entry.Serial))).IfNone(this);

    public Option<ValueSet> Toward(long serial) {
        Seq<HistoryEntry> steps = Done.TakeWhile(entry => entry.Serial >= serial).Strict();
        return steps.Last.Filter(entry => entry.Serial == serial)
            .Map(_ => steps.Fold(ValueDiff.Unchanged, static (later, entry) => entry.Diff.Then(later)).Before());
    }
}

public closed record HistoryScope {
    public sealed record ApplicationScope(Atom<HashMap<Guid, ValueHistory>> Registry) : HistoryScope;

    public sealed record DocumentScope(RhinoDoc Doc, Option<Redraw> Redraw = default) : HistoryScope;

    public IO<Atom<HashMap<Guid, ValueHistory>>> Histories
        => this switch {
            ApplicationScope { Registry: var registry } => IO.pure(registry),
            DocumentScope { Doc: var doc } => Of(doc),
        };

    internal static IO<Atom<HashMap<Guid, ValueHistory>>> Of(RhinoDoc doc) => IO.lift(() => doc.RuntimeData.GetValue(typeof(ValueHistory), static _ => Atom(HashMap<Guid, ValueHistory>())));
}

public sealed record HistoryFrame(HistoryLimits Limits, IO<Instant> Now)
    : ArchiveFrame<HashMap<Guid, ValueHistory>>(
        0x4849_5354u, DictionaryCodec.Json<HashMap<Guid, ValueHistory>>(nameof(ValueHistory), 3), HashMap<Guid, ValueHistory>(), Histories, Restored) {
    public HistoryBinding Bind(RhinoDoc doc, Guid id, string caption, BindingGroup group, Option<Redraw> redraw = default)
        => new(id, caption, group, new HistoryScope.DocumentScope(doc, redraw), Limits, Now);

    private static IO<HashMap<Guid, ValueHistory>> Histories(RhinoDoc doc, FileWriteOptions options)
        => options.WriteAsTemplate switch {
            true => IO.pure(HashMap<Guid, ValueHistory>()),
            false => HistoryScope.Of(doc).Bind(static registry => registry.ValueIO),
        };

    private static IO<Unit> Restored(RhinoDoc doc, HashMap<Guid, ValueHistory> histories) => HistoryScope.Of(doc).Bind(registry => registry.SwapIO(held => histories + held)).Map(unit);
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed record HistoryBinding(Guid Id, string Caption, BindingGroup Group, HistoryScope Scope, HistoryLimits Limits, IO<Instant> Now) {
    private static readonly ConditionalWeakTable<Atom<HashMap<Guid, ValueHistory>>, AsyncSemaphore> s_gates = [];

    // --- [READS]

    public IO<ValueHistory> History
        => from histories in Scope.Histories
           from held in histories.ValueIO
           select held.Find(Id).IfNone(ValueHistory.Initial);

    // --- [WRITES]

    public IO<ValueDiff> Commit(ValueSet incoming, HashSet<EntryKey> locks) => Serialized(history => Commit(history, incoming, locks));

    private IO<ValueDiff> Commit(ValueHistory history, ValueSet incoming, HashSet<EntryKey> locks) => Now.Bind(at => Write(history, incoming, locks, diff => history.Committed(diff, at, Limits)));

    public IO<ValueDiff> Commit(ValueDiff diff)
        => Serialized(prior =>
            from bindings in Group.Targets
            let targets = bindings.ToLookup(static binding => binding.Owner, static binding => binding.Target, StringComparer.Ordinal)
            from rows in IO.lift(toSeq(diff.Changes.AsIterable()).Traverse(entry =>
                (entry.Key.Target.ToNullable(), toSeq(targets[entry.Key.Owner]).Strict()) switch {
                    (Guid target, var ids) when ids.Exists(id => id == target) => Fin.Succ(entry),
                    (null, [var only]) => (Key: entry.Key with { Target = only }, entry.Value),
                    (null, [_, _, ..]) => Fault.Of(RhinoReason.Mismatched, entry.Key),
                    _ => Fault.Of(RhinoReason.Missing, entry.Key),
                }).As())
            from unique in IO.lift(Conversions.Unique(rows, static row => row.Key))
            let addressed = new ValueDiff(toHashMap(unique))
            from at in Now
            from moved in Move(prior, prior.Committed(addressed, at, Limits))
            select addressed);

    public IO<Unit> Clear => Scope.Histories.Bind(histories => histories.SwapIO(held => held.Remove(Id))).Map(unit);

    private IO<ValueDiff> Write(ValueHistory prior, ValueSet target, HashSet<EntryKey> locks, Func<ValueDiff, ValueHistory> advance) {
        IO<ValueDiff> edit =
            from change in Group.Swap(target, locks)
            from recorded in Preference.Exchange(IO.lift(() => advance(change.Diff)).Bind(next => Record(prior, next, change.Diff)), change.Restore)
            select change.Diff;
        return Scope switch {
            HistoryScope.ApplicationScope => edit.Uninterrupted,
            HistoryScope.DocumentScope { Doc: var doc, Redraw: var redraw } => Commits.Commit(doc, Caption, edit.Uninterrupted, redraw).Map(static committed => committed.Value),
        };
    }

    private IO<Unit> Record(ValueHistory prior, ValueHistory next, ValueDiff diff)
        => Scope switch {
            HistoryScope.DocumentScope { Doc: var doc } when !diff.Changes.IsEmpty && doc.UndoRecordingIsActive =>
                UndoRecords.Register(doc, Caption, Move(next, prior), Move(prior, next)) >> Move(prior, next),
            HistoryScope.DocumentScope or HistoryScope.ApplicationScope => Move(prior, next),
        };

    private IO<Unit> Move(ValueHistory prior, ValueHistory next)
        => from registry in Scope.Histories
           from result in registry.SwapIO(held => held.Find(Id).IfNone(ValueHistory.Initial) == prior
               ? next == ValueHistory.Initial ? held.Remove(Id) : held.AddOrUpdate(Id, next)
               : held)
           from moved in IO.lift(Fault.Unless(result.Find(Id).IfNone(ValueHistory.Initial) == next, RhinoReason.Mismatched, Id))
           select unit;

    // --- [STEPS]

    public IO<ValueDiff> Undo
        => Taken(static history => history.Done.Head,
            (history, entry) => Write(history, entry.Diff.Before(), [], _ => history.Undo(entry.Serial)));

    public IO<ValueDiff> Redo
        => Taken(static history => history.Undone.Head,
            (history, entry) => Write(history, entry.Diff.After(), [], _ => history.Redo(entry.Serial)));

    public IO<ValueDiff> Restore(long serial) => Serialized(history => IO.lift(Conversions.Required(history.Toward(serial))).Bind(target => Commit(history, target, [])));

    public IO<ValueDiff> Revert(EntryKey key)
        => Taken(
            history => history.Done.Find(entry => entry.Diff.Changes.Keys.Any(key.Includes)),
            (history, entry) => Commit(history, entry.Diff.Before().Scoped(Some(IterableNE.singleton(key))), []));

    private IO<ValueDiff> Taken(Func<ValueHistory, Option<HistoryEntry>> entry, Func<ValueHistory, HistoryEntry, IO<ValueDiff>> step)
        => Serialized(history => entry(history).Match(Some: held => step(history, held), None: static () => IO.pure(ValueDiff.Unchanged)));

    private IO<T> Serialized<T>(Func<ValueHistory, IO<T>> step)
        => (from histories in Scope.Histories
            from entered in use(IO.liftAsync(environment => s_gates.GetValue(histories, static _ => new AsyncSemaphore(1)).EnterAsync(environment.Token)))
            from history in History
            from result in step(history)
            select result).Bracket();
}
