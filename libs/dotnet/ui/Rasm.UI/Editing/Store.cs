using System.Globalization;
using Rasm.Traversals;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;

namespace Rasm.UI.Editing;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class EditPhase {
    public static readonly EditPhase Begin = new(), Preview = new(), Step = new(), Commit = new(), Cancel = new();
}

public sealed record Edit<T>(EditPhase Phase, Func<T, Fin<T>> Change) where T : notnull {
    public static Edit<T> To(EditPhase phase, T value) => new(phase, _ => value);

    public Edit<TOuter> In<TOuter>(Func<TOuter, Option<T>> read, Func<TOuter, T, Fin<TOuter>> write) where TOuter : notnull
        => new(Phase, outer => read(outer).ToFin(Fault.Of(UIReason.Missing, typeof(T))).Bind(Change).Bind(next => write(outer, next)));
}

public sealed record Snapshot<T>(Seq<T> Targets, Func<Property<T>, Edit<T>, IO<Unit>> Edited) where T : notnull {
    public Option<T> Default { get; init; }
    public HashMap<Key, Error> Refused { get; init; }
    public Option<Key> Held { get; init; }
    public QuantityFormat Format { get; init; } = new(CultureInfo.InvariantCulture);
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class Store<T> : IDisposable where T : notnull {

    // --- [STATE]

    private static readonly Func<T, Fin<T>> s_kept = static value => value;

    private readonly StateSource<T> _source;
    private readonly Atom<Held> _held;
    private readonly Atom<Option<ForkIO<Unit>>> _following = Atom(Option<ForkIO<Unit>>.None);
    private readonly Conduit<Snapshot<T>, Snapshot<T>> _changes = Conduit.make(Buffer<Snapshot<T>>.Newest(1));

    private Store(StateSource<T> source, Seq<T> targets) => (_source, _held) = (source, Atom(new Held(targets)));

    public IO<Snapshot<T>> Now => _held.ValueIO.Map(Shown);

    public Source<Snapshot<T>> Changed => _changes.Source;

    // --- [LIFETIME]

    public static IO<Store<T>> Open(StateSource<T> source)
        => from targets in source.Read
           let store = new Store<T>(source, targets)
           from following in source.Changed.ReduceIO(unit, (_, _) => store.Followed.Map(static done => Reduced.Continue(done))).Fork()
           from _ in store._following.SwapIO(_ => Some(following))
           select store;

    public void Dispose()
        => ignore((
            from held in _held.SwapIO(Ended)
            from _ in held.Writes.MapM(write => Written(write))
            from following in _following.ValueIO
            from __ in following.Map(static fork => fork.Cancel).IfNone(unitIO)
            from ___ in _changes.Complete()
            select unit).RunSafe());

    // --- [EDITS]

    private IO<Unit> Edited(Property<T> property, Edit<T> edit)
        => from held in _held.SwapIO(held => Next(held, property.Key, property.Name, edit))
           from _ in held.Writes.MapM(write => Written(write))
           from __ in (held.Writes switch {
               { IsEmpty: true } => _changes.Post(Shown(held)),
               _ => Followed,
           })
           select unit;

    private IO<Unit> Written((Key Key, Commit<T> Commit) write)
        => _source.Write(write.Commit).IfFail(error => _held.SwapIO(held => held with { Refused = held.Refused.AddOrUpdate(write.Key, error) }).Map(static _ => unit));

    private IO<Unit> Followed
        => from targets in _source.Read
           from held in _held.SwapIO(held => held with { Source = targets, Writes = [] })
           from _ in _changes.Post(Shown(held))
           select unit;

    private Snapshot<T> Shown(Held held)
        => new(held.Draft.Bind(draft => held.Source.Traverse(draft.Shown).As().ToOption()).IfNone(held.Source), Edited) {
            Refused = held.Refused,
            Held = held.Draft.Map(static draft => draft.Key),
        };

    // --- [TRANSITIONS]

    private static Held Ended(Held held) => held with { Draft = None, Writes = held.Draft.ToSeq().Bind(static draft => draft.Ending) };

    private static Held Next(Held held, Key key, string name, Edit<T> edit) {
        Held open = held.Draft.Filter(kept => kept.Key == key).Map(_ => held with { Writes = [] }).IfNone(() => Ended(held));
        Draft draft = open.Draft.IfNone(() => new Draft(key, name, s_kept, s_kept, Pending: false));
        Func<T, Fin<T>> next = value => draft.Steps(value).Bind(edit.Change);
        return edit.Phase.Switch(
            (Held: held, Open: open, Draft: draft, Next: next, Moved: open.Source.Traverse(next).As(), Cleared: open.Refused.Remove(key), Key: key, Name: name),
            begin: static state => Ended(state.Held) with {
                Draft = new Draft(state.Key, state.Name, s_kept, s_kept, Pending: false),
                Refused = state.Held.Refused.Remove(state.Key),
            },
            preview: static state => state.Moved
                .Map(_ => state.Open with { Draft = state.Draft with { Shown = state.Next }, Refused = state.Cleared })
                .IfFail(_ => state.Open with { Draft = state.Draft }),
            step: static state => state.Moved
                .Map(_ => state.Open with { Draft = state.Draft with { Steps = state.Next, Shown = state.Next, Pending = true }, Refused = state.Cleared })
                .IfFail(error => state.Open with { Draft = state.Draft, Refused = state.Open.Refused.AddOrUpdate(state.Key, error) }),
            commit: static state => state.Moved
                .Map(_ => state.Open with { Draft = None, Writes = state.Open.Writes.Add((state.Key, new Commit<T>(state.Name, state.Next))), Refused = state.Cleared })
                .IfFail(error => state.Open with {
                    Draft = None,
                    Writes = state.Open.Writes + state.Draft.Ending,
                    Refused = state.Open.Refused.AddOrUpdate(state.Key, error),
                }),
            cancel: static state => state.Open with { Draft = None, Refused = state.Cleared });
    }

    private sealed record Draft(Key Key, string Name, Func<T, Fin<T>> Steps, Func<T, Fin<T>> Shown, bool Pending) {
        internal Seq<(Key Key, Commit<T> Commit)> Ending
            => Pending switch {
                true => [(Key, new Commit<T>(Name, Steps))],
                false => [],
            };
    }

    private sealed record Held(Seq<T> Source) {
        internal Option<Draft> Draft { get; init; }
        internal HashMap<Key, Error> Refused { get; init; }
        internal Seq<(Key Key, Commit<T> Commit)> Writes { get; init; }
    }
}
