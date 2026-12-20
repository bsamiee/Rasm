using System.Numerics;
using LanguageExt.ClassInstances;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Input;
using Rasm.Presentation.Plotting;
using SkiaSharp;

namespace Rasm.Presentation.Parts;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct StrokePoint(Vector2 At, NodaTime.Duration Time) {
    public Option<Stylus> Stylus { get; init; }
}

public closed partial record Part {
    public sealed record Trace(Func<Seq<StrokePoint>, EditPhase, IO<Unit>> Drawn) : Part {
        public bool Closed { get; init; }

        internal Option<Reply> Traced(Gesture.Press press, HitTarget aim)
            => aim.Frame.Bind(frame => new Tracking<Seq<StrokePoint>>([],
                [Tracking<Seq<StrokePoint>>.Observe(identity, (phase, points) => Drawn(points, phase))], CursorShape.Crosshair) {
                Step = (_, next) => next is Gesture.Press traced
                    ? Some(traced.Trail.Choose(point => frame.At(new SKPoint(point.At.X, point.At.Y)).Map(at => point with { At = at })))
                    : None,
                Released = points => Closed && points is [var first, _, _, ..] ? points.Add(first) : points,
            }.Began(press));
    }
}

internal sealed record Tracking<TState> where TState : notnull {

    // --- [STATE]

    private TState Start { get; }
    private TState Last { get; init; }
    private bool Dragging { get; init; }
    private Seq<(Func<EditPhase, TState, TState, Option<IO<Unit>>> Emit, bool Opened)> Held { get; init; }

    internal CursorShape Cursor { get; init; }
    internal Func<TState, Gesture, Option<TState>> Step { get; init; } = static (_, _) => None;
    internal Option<Func<TState, TState, Gesture, Option<TState>>> Advance { get; init; }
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

    internal Option<Reply> Began(Gesture first) => Evolved(first).Map(state => Continued(state, first is Gesture.Press { Dragged.IsSome: true }));

    internal Option<Reply> Stepped(Gesture gesture) => Stepped(start => Step(start, gesture));

    internal Option<Reply> Stepped(Func<TState, Option<TState>> next) => next(Start).Map(state => new Reply(Held.Choose(held => held.Emit(EditPhase.Commit, Start, state)), None));

    private Reply Continued(TState state, bool dragging) {
        Seq<(Func<EditPhase, TState, TState, Option<IO<Unit>>> Emit, bool Opened, Option<IO<Unit>> Effect)> moved = Held.Map(held => {
            Option<IO<Unit>> effect = held.Emit(held.Opened ? EditPhase.Preview : EditPhase.Begin, Last, state);
            return (held.Emit, Opened: held.Opened || effect.IsSome, Effect: effect);
        }).Strict();
        return new(moved.Choose(static held => held.Effect),
            Some((this with { Last = state, Dragging = dragging, Held = moved.Map(static held => (held.Emit, held.Opened)).Strict() }).Track));
    }

    private Track Track
        => new(gesture => Evolved(gesture).Map(state => Continued(state, gesture is Gesture.Press { Dragged.IsSome: true })).IfNone(() => Continued(Last, Dragging)),
            gesture => Ended(Released(Evolved(gesture).IfNone(Last))),
            () => Held.Filter(static held => held.Opened).Choose(held => held.Emit(EditPhase.Cancel, Start, Start))) {
            Cursor = Dragging && Cursor == CursorShape.Grab ? CursorShape.Grabbing : Cursor,
            Detent = Detent(Last),
            Preview = Preview(Last),
            Lifted = Dragging ? Lifted(Last) : None,
        };

    private Seq<IO<Unit>> Ended(TState state)
        => Held.Choose(held => held.Emit(EditPhase.Commit, Start, state)
            || (held.Opened ? held.Emit(EditPhase.Cancel, Start, Start) : None));

    private Option<TState> Evolved(Gesture gesture)
        => Advance.Match(Some: move => move(Start, Last, gesture), None: () => Step(Start, gesture));
}
