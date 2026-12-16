using System.Numerics;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using SkiaSharp;

namespace Rasm.UI.Parts;

// --- [MODELS] --------------------------------------------------------------------------

public closed partial record Part {

    // --- [GESTURES]

    internal Option<Reply> Began(Gesture gesture, HitTarget aim)
        => this switch {
            Press press => gesture is Gesture.Press ? Some(press.Holding(aim.Owner.Bounds)) : None,
            Choose choose => gesture is Gesture.Press press ? choose.Grasped(press, aim) : None,
            Drag drag => drag.Grasped(gesture, aim),
            Navigate navigate => navigate.Grasped(gesture, aim),
            Trace trace => gesture is Gesture.Press press ? trace.Traced(press, aim) : None,
            Select select => gesture is Gesture.Press press ? select.Spanned(press, aim) : None,
            Enter enter => gesture is Gesture.Press ? Some(enter.Opened(aim)) : None,
            Chord or Browse => gesture is Gesture.Press ? Some(new Reply([], None)) : None,
        };

    internal Option<Reply> Performed(Gesture gesture, HitTarget aim)
        => this switch {
            Press press => gesture is Gesture.Perform perform ? press.Acted(perform.Act, aim.Owner.Bounds).Map(static effect => new Reply([effect], None)) : None,
            Choose choose => gesture is Gesture.Perform perform ? choose.Acted(perform, aim) : None,
            Drag drag => drag.Acted(gesture, aim),
            Navigate navigate => navigate.Acted(gesture, aim),
            Trace => None,
            Select select => gesture is Gesture.Perform { Act: var act } && act == Act.SelectAll ? select.Whole(aim) : None,
            Enter enter => enter.Edited(gesture, aim),
            Chord chord => chord.Recorded(gesture),
            Browse => gesture is Gesture.Perform { Act.Activates: true } ? Some(new Reply([], None)) : None,
        };

    internal HashSet<Seq<Key>> Offers(LayoutNode owner)
        => this switch {
            Choose choose => toHashSet(owner.Path.Cons(choose.Tiles(owner).Map(static tile => tile.Layout.Path))),
            Drag drag => drag.Offered(owner),
            Press or Navigate or Trace or Select or Enter or Chord or Browse => [owner.Path],
        };

    internal Option<Seq<Key>> Revealed(LayoutNode layout)
        => this switch {
            Choose choose => choose.Led(layout),
            Drag drag => drag.Led(layout),
            Press or Navigate or Trace or Select or Enter or Chord or Browse => None,
        };

    internal Seq<IO<Unit>> Watched(Option<HoverState> before, HoverState after)
        => this switch {
            Choose choose => choose.Reported(before, after),
            Press or Drag or Navigate or Trace or Select or Enter or Chord or Browse => [],
        };

    // --- [CASES]

    public sealed record Press(Func<SKRect, IO<Unit>> Run) : Part {
        public Option<NodaTime.Duration> Repeats { get; init; }
        public Option<Func<SKRect, IO<Unit>>> Secondary { get; init; }
        public Option<IO<Unit>> Reset { get; init; }
        public Option<IO<Unit>> Delete { get; init; }

        public Option<Func<SKRect, IO<Unit>>> Activated { get; init; }
        public Option<Func<bool, IO<Unit>>> Held { get; init; }

        internal Reply Holding(SKRect bounds)
            => new([], Some(new Track(_ => Holding(bounds),
                gesture => gesture is Gesture.Press press && bounds.Contains(press.Pointer) ? [Run(bounds)] : [],
                static () => [])));

        internal Option<IO<Unit>> Acted(Act act, SKRect bounds)
            => act.SwitchPartially(
                (Press: this, Bounds: bounds),
                @default: static (held, action) => action.Activates
                    ? Some(held.Press.Held.Map(hold => hold(true).Bind(_ => hold(false)).Bind(_ => held.Press.Run(held.Bounds))).IfNone(() => held.Press.Run(held.Bounds)))
                    : None,
                showMenu: static held => held.Press.Secondary.Map(secondary => secondary(held.Bounds)),
                reset: static held => held.Press.Reset,
                delete: static held => held.Press.Delete);
    }

    public sealed record Trace(Func<Seq<StrokePoint>, EditPhase, IO<Unit>> Drawn) : Part {
        public bool Closed { get; init; }

        internal Option<Reply> Traced(Gesture.Press press, HitTarget aim)
            => aim.Frame.Bind(frame => new Tracking<Seq<StrokePoint>>([],
                [Tracking<Seq<StrokePoint>>.Observe<Seq<StrokePoint>>(identity, (phase, points) => Drawn(points, phase))], CursorShape.Crosshair) {
                Step = (_, next) => next is Gesture.Press traced
                    ? Some(traced.Trail.Choose(point => frame.At(new SKPoint(point.At.X, point.At.Y)).Map(at => point with { At = at })))
                    : None,
                Released = points => Closed && points is [var first, _, _, ..] ? points.Add(first) : points,
            }.Began(press));
    }

    public sealed record Chord(Bound<Shortcut> Value) : Part {
        internal Option<Reply> Recorded(Gesture gesture)
            => gesture switch {
                Gesture.Perform perform when perform.Act == Act.Cancel => Some(new Reply(Dropped, None)),
                Gesture.Press or Gesture.Scroll or Gesture.Magnify or Gesture.Rotate or Gesture.Perform or Gesture.Typed or Gesture.Composing => None,
            };

        internal (Shortcut.Pressed Chord, Reply Reply) Struck(Shortcut.Pressed stroke, Option<Shortcut.Pressed> recorded)
            => Recording(recorded.Map(held => Appended(held, stroke)).IfNone(stroke));

        private Seq<IO<Unit>> Dropped => [Value.Edited(new Edit<Shortcut>(EditPhase.Cancel, static held => held))];

        private (Shortcut.Pressed Chord, Reply Reply) Recording(Shortcut.Pressed chord)
            => (chord, new Reply([Value.Write(EditPhase.Step, chord)], Some(new Track(_ => Recording(chord).Reply, _ => [Value.Write(EditPhase.Commit, chord)], () => Dropped))));

        private static Shortcut.Pressed Appended(Shortcut.Pressed held, Shortcut.Pressed stroke)
            => held with { Then = held.Then.Map(next => Appended(next, stroke)).IfNone(stroke) };
    }

    public sealed record Browse(FileRules Rules, Option<string> Current, Func<string, IO<Unit>> Chosen) : Part;
}

public readonly record struct StrokePoint(Vector2 At, NodaTime.Duration Time) {
    public Option<Stylus> Stylus { get; init; }
}
