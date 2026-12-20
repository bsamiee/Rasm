using System.Numerics;
using LanguageExt.ClassInstances;
using Rasm.Skia.Editing;
using Rasm.Skia.Input;
using Rasm.Skia.Plotting;

namespace Rasm.Skia.Parts;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct StrokePoint(Vector2 At, NodaTime.Duration Time) {
    public Option<Stylus> Stylus { get; init; }
}

public closed partial record Part {
    public sealed record Trace(Func<Seq<StrokePoint>, EditPhase, IO<Unit>> Drawn) : Part {
        public bool Closed { get; init; }

        internal Option<Reply> Traced(Gesture.Press press, HitTarget aim)
            => aim.Frame.Bind(frame => {
                Seq<StrokePoint> Projected(Seq<StrokePoint> trail)
                    => trail.Filter(static point => Figure.Placeable(point.At))
                        .Choose(point => frame.At(point.At).Filter(Figure.Placeable).Map(at => point with { At = at })).Strict();

                return new Tracking<(int Seen, Seq<StrokePoint> Points)>((0, []),
                    [Tracking<(int Seen, Seq<StrokePoint> Points)>.Observe(static state => state.Points, (phase, points) => Drawn(points, phase))],
                    CursorShape.Crosshair) {
                    Step = (_, last, next) => next is Gesture.Press traced
                        ? Some((traced.Trail.Count, traced.Trail.Count >= last.Seen
                            ? last.Points + Projected(traced.Trail.Skip(last.Seen)) : Projected(traced.Trail)))
                        : None,
                    Released = state => Closed && state.Points is [var first, _, _, ..] ? state with { Points = state.Points.Add(first) } : state,
                }.Began(press);
            });
    }
}

internal sealed record Tracking<TState> where TState : notnull {

    // --- [STATE]

    private TState Start { get; }
    private TState Last { get; init; }
    private bool Dragging { get; init; }
    private Seq<(Func<EditPhase, TState, TState, Option<IO<Unit>>> Emit, bool Opened)> Held { get; init; }

    internal CursorShape Cursor { get; init; }
    internal Func<TState, TState, Gesture, Option<TState>> Step { get; init; } = static (_, _, _) => None;
    internal Func<TState, TState> Released { get; init; } = static state => state;
    internal Func<TState, Option<Vector2>> Detent { get; init; } = static _ => None;
    internal Func<TState, Option<Figure>> Preview { get; init; } = static _ => None;
    internal Func<TState, Option<IO<Transfer>>> Lifted { get; init; } = static _ => None;

    internal Tracking(TState start, Seq<Func<EditPhase, TState, TState, Option<IO<Unit>>>> observers, CursorShape cursor) {
        Start = start;
        Last = start;
        Held = observers.Map(static emit => (emit, false)).Strict();
        Cursor = cursor;
    }

    internal static Func<EditPhase, TState, TState, Option<IO<Unit>>> Observe<T>(Func<TState, T> project, Func<EditPhase, T, IO<Unit>> write)
        where T : notnull
        => (phase, from, to) => {
            T value = project(to);
            return phase == EditPhase.Cancel || !EqDefault<T>.Equals(project(from), value) ? Some(write(phase, value)) : None;
        };

    // --- [STEPS]

    internal Option<Reply> Began(Gesture first) => Step(Start, Last, first).Map(state => Continued(state, first is Gesture.Press { Dragged.IsSome: true }));

    internal Option<Reply> Stepped(Gesture gesture) => Stepped(start => Step(start, start, gesture));

    internal Option<Reply> Stepped(Func<TState, Option<TState>> next)
        => from state in next(Start)
           let effects = Held.Choose(held => held.Emit(EditPhase.Commit, Start, state)).Strict()
           where !effects.IsEmpty
           select new Reply(effects, None);

    private Reply Continued(TState state, bool dragging) {
        Seq<(Func<EditPhase, TState, TState, Option<IO<Unit>>> Emit, bool Opened, Option<IO<Unit>> Effect)> moved = Held.Map(held => {
            Option<IO<Unit>> effect = held.Emit(held.Opened ? EditPhase.Preview : EditPhase.Begin, Last, state);
            return (held.Emit, Opened: held.Opened || effect.IsSome, Effect: effect);
        }).Strict();
        return new(moved.Choose(static held => held.Effect),
            Some((this with { Last = state, Dragging = dragging, Held = moved.Map(static held => (held.Emit, held.Opened)).Strict() }).Track));
    }

    private Track Track
        => new(gesture => Step(Start, Last, gesture).Map(state => Continued(state, gesture is Gesture.Press { Dragged.IsSome: true }))
                .IfNone(() => new Reply([], Some(Track))),
            gesture => Ended(Released(Step(Start, Last, gesture).IfNone(Last))),
            () => Held.Filter(static held => held.Opened).Choose(held => held.Emit(EditPhase.Cancel, Start, Start))) {
            Cursor = Dragging && Cursor == CursorShape.Grab ? CursorShape.Grabbing : Cursor,
            Detent = Detent(Last),
            Preview = Preview(Last),
            Lifted = Dragging ? Lifted(Last) : None,
        };

    private Seq<IO<Unit>> Ended(TState state)
        => Held.Choose(held => held.Emit(EditPhase.Commit, Start, state)
            || (held.Opened ? held.Emit(EditPhase.Cancel, Start, Start) : None));
}
