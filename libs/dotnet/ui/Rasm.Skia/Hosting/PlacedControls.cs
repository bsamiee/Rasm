using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Layout;
using Rasm.Traversals;
using SkiaSharp;

namespace Rasm.Skia.Hosting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PlacedControls<TControl>(
    Func<Key, (SKRect Frame, SKRect Clip), Option<AccessibilityNode>, IO<TControl>> Added,
    Func<TControl, (SKRect Frame, SKRect Clip), IO<TControl>> Moved,
    Func<TControl, IO<Unit>> Removed) where TControl : notnull {
    public HashMap<Key, ((SKRect Frame, SKRect Clip) At, TControl Control)> Controls { get; private init; }
    private (SKPoint Origin, Option<SKRect> Clip) Surface { get; init; }

    public IO<Unit> Released => RunAll(toSeq(Controls.Values).Map(held => Release(held.Control))).Uninterrupted;

    public IO<(PlacedControls<TControl> Next, Option<Error> Cleanup)> Settled(
        PaneChange.Placed placed, Option<AccessibilityTree> spoken, Func<PlacedControls<TControl>, IO<Unit>>? adopt = null)
        => Settled(placed.Controls, Surface, spoken, adopt);

    public IO<(PlacedControls<TControl> Next, Option<Error> Cleanup)> Repositioned(
        SKPoint origin, Option<SKRect> clip, Func<PlacedControls<TControl>, IO<Unit>>? adopt = null)
        => Settled(Controls.Map(static held => held.At), (origin, clip), None, adopt);

    private IO<(PlacedControls<TControl> Next, Option<Error> Cleanup)> Settled(HashMap<Key, (SKRect Frame, SKRect Clip)> wanted,
        (SKPoint Origin, Option<SKRect> Clip) surface, Option<AccessibilityTree> spoken, Func<PlacedControls<TControl>, IO<Unit>>? adopt) {
        return surface == Surface && Controls.Map(static held => held.At) == wanted
            ? IO.pure((this, Option<Error>.None))
            : IO.lift(static () => Atom(Seq<IO<Unit>>())).Bind(undo => toSeq(wanted.AsIterable())
                .FoldM(HashMap<Key, ((SKRect Frame, SKRect Clip) At, TControl Control)>(), (placed, next) =>
                    Place(next.Key, next.Value, undo).Map(control => placed.Add(next.Key, (next.Value, control))))
                .Bind(placed => Committed(this with { Controls = placed, Surface = surface }, undo))
                .Ensuring(_ => RunAll(undo.Value)));

        IO<TControl> Place(Key key, (SKRect Frame, SKRect Clip) at, Atom<Seq<IO<Unit>>> undo)
            => Controls.Find(key).Match(
                Some: held => (Projected(Surface, held.At), Projected(surface, at)) is var (prior, next) && prior != next
                    ? IO.lift(() => Moved(held.Control, next)).Flatten().Ensuring(outcome => undo.SwapIO(steps =>
                        IO.lift(() => Moved(outcome.IfFail(held.Control), prior)).Flatten().Map(static _ => unit).Cons(steps)))
                    : IO.pure(held.Control),
                None: () => IO.lift(() => Added(key, Projected(surface, at), spoken.Bind(tree => tree.Find(key)))).Flatten().Ensuring(outcome => outcome.Match(
                    Succ: control => undo.SwapIO(steps => Release(control).Cons(steps)).Map(static _ => unit),
                    Fail: static _ => unitIO)));

        IO<(PlacedControls<TControl> Next, Option<Error> Cleanup)> Committed(PlacedControls<TControl> next, Atom<Seq<IO<Unit>>> undo)
            => (from adopted in adopt?.Invoke(next) ?? unitIO
                from disarmed in undo.SwapIO(static _ => Seq<IO<Unit>>())
                from cleanup in RunAll(toSeq(Controls.AsIterable()).Filter(held => !wanted.ContainsKey(held.Key)).Map(held => Release(held.Value.Control)))
                    .Map(static _ => Option<Error>.None).Catch(static error => IO.pure(Some(error)))
                select (next, cleanup)).Uninterrupted;

        static (SKRect Frame, SKRect Clip) Projected((SKPoint Origin, Option<SKRect> Clip) surface, (SKRect Frame, SKRect Clip) at) {
            SKRect clip = NodePlace.Absolute(at.Clip, surface.Origin);
            return (NodePlace.Absolute(at.Frame, surface.Origin), surface.Clip.Map(bounds => SKRect.Intersect(clip, bounds)).IfNone(clip));
        }
    }

    private IO<Unit> Release(TControl control) => IO.lift(() => Removed(control)).Flatten();

    private static IO<Unit> RunAll(Seq<IO<Unit>> steps)
        => steps.FoldM(Option<Error>.None, static (errors, step) => step.Map(_ => errors)
                .Catch(fault => IO.pure(Some(errors.Fold(fault, static (latest, prior) => prior + latest)))))
            .Bind(static errors => errors.Match(Some: IO.fail<Unit>, None: static () => unitIO)).As();
}
