using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Traversals;
using SkiaSharp;

namespace Rasm.Skia.Hosting;

public sealed record PlacedControls<TControl>(
    Func<Key, (SKRect Frame, SKRect Clip), Option<AccessibilityNode>, IO<TControl>> Added,
    Func<TControl, (SKRect Frame, SKRect Clip), IO<TControl>> Moved,
    Func<TControl, IO<Unit>> Removed) where TControl : notnull {
    public HashMap<Key, ((SKRect Frame, SKRect Clip) At, TControl Control)> Controls { get; private init; }

    public IO<Unit> Released => Release(toSeq(Controls.Values).Map(static held => held.Control));

    public IO<PlacedControls<TControl>> Reconciled(PaneChange.Placed placed, Option<AccessibilityTree> spoken)
        => (from rollback in use(static () => Atom(unitIO), static journal => journal.Value).Uninterrupted
            from kept in toSeq(placed.Controls.AsIterable()).FoldM(HashMap<Key, ((SKRect Frame, SKRect Clip) At, TControl Control)>(),
                (held, wanted) => Placed(wanted.Key, wanted.Value, spoken, rollback).Map(control => held.Add(wanted.Key, (wanted.Value, control))))
            from removed in Release(toSeq(Controls.AsIterable()).Filter(entry => !kept.ContainsKey(entry.Key)).Map(static entry => entry.Value.Control))
            from commit in rollback.SwapIO(static _ => unitIO)
            select this with { Controls = kept }).Bracket();

    private IO<TControl> Placed(Key key, (SKRect Frame, SKRect Clip) at, Option<AccessibilityTree> spoken, Atom<IO<Unit>> rollback)
        => Controls.Find(key).Match(
            Some: held => held.At == at ? IO.pure(held.Control) : Moved(held.Control, at).Bind(control => Remember(rollback, control, Moved(control, held.At).Map(unit))),
            None: () => Added(key, at, spoken.Bind(tree => tree.Find(key))).Bind(control => Remember(rollback, control, Removed(control))));

    private IO<Unit> Release(Seq<TControl> controls) => controls.FoldM(unit, (_, control) => Removed(control));

    private static IO<TControl> Remember(Atom<IO<Unit>> rollback, TControl control, IO<Unit> restore)
        => rollback.SwapIO(prior => restore.Ensuring(prior)).Map(_ => control);
}
