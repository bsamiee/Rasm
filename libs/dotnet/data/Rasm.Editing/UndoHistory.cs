using Rasm.Traversals;

namespace Rasm.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class UndoHistory {
    private sealed record Entry(string Name, IO<Unit> Undo, IO<Unit> Redo);

    private readonly Atom<(Seq<Entry> Done, Seq<Entry> Undone)> _entries = Atom((Done: Seq<Entry>(), Undone: Seq<Entry>()));
    private readonly Broadcast<Unit> _changes = new(replay: true);
    private readonly SerialGate _gate = new(typeof(UndoHistory));
    private readonly Option<int> _depth;

    public UndoHistory(Option<int> depth = default) {
        depth.IfSome(static count => ArgumentOutOfRangeException.ThrowIfNegativeOrZero(count));
        _depth = depth;
    }

    public StateReading<(Seq<string> Undo, Seq<string> Redo)> Names
        => new(_entries.ValueIO.Map(static held => (held.Done.Map(static entry => entry.Name).Strict(), held.Undone.Map(static entry => entry.Name).Strict())), _changes.Source);

    public IO<Unit> Undo => Stepped(static held => held.Done.Head.Map(entry => (entry.Undo, (held.Done.Tail, entry.Cons(held.Undone)))));
    public IO<Unit> Redo => Stepped(static held => held.Undone.Head.Map(entry => (entry.Redo, (entry.Cons(held.Done), held.Undone.Tail))));

    public StateSource<T> Recorded<T>(StateSource<T> source) where T : notnull
        => source with {
            Write = commit => _gate.Run(
            from before in source.Targets
            from after in IO.lift(StateSource.Changed(before, commit))
            let changes = StateSource.Differences(before, after)
            let edit = StateSource.Replacing(source, commit.Name, changes)
            from recorded in when(!changes.IsEmpty, (StateSource.AppliedTogether([edit])
                >> Moved(held => (_depth.Fold(new Entry(commit.Name, edit.Revert, edit.Write).Cons(held.Done), static (done, count) => done.Take(count).Strict()), []))).Uninterrupted).As()
            select unit)
        };

    private IO<Unit> Stepped(Func<(Seq<Entry> Done, Seq<Entry> Undone), Option<(IO<Unit> Run, (Seq<Entry> Done, Seq<Entry> Undone) Next)>> step)
        => _gate.Run(_entries.ValueIO.Bind(held => step(held).Match(
            Some: found => (found.Run >> Moved(_ => found.Next)).Uninterrupted,
            None: static () => unitIO)));

    private IO<Unit> Moved(Func<(Seq<Entry> Done, Seq<Entry> Undone), (Seq<Entry> Done, Seq<Entry> Undone)> change)
        => _entries.SwapIO(change).Bind(_ => _changes.Publish(unit));
}
