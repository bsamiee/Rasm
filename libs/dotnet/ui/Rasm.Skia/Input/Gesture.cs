using System.Numerics;
using MathNet.Numerics;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Skia.Figures;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Mounting;
using SkiaSharp;

namespace Rasm.Skia.Input;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record Gesture(KeyModifiers Modifiers = KeyModifiers.None) {
    internal sealed record Press(SKPoint From, Option<SKPoint> Dragged, PointerButton Button, int Clicks) : Gesture {
        internal SKPoint Pointer { get; init; } = From;
        internal Seq<StrokePoint> Trail { get; init; }
        internal bool RecordsTrail { get; init; } = true;
        internal Vector2 Scrolled { get; init => field = InputCoordinates.Finite(value); }
        internal bool Ended { get; init; }

        internal SKPoint At => Dragged.IfNone(From);

        internal bool Clicked => Ended && Dragged.IsNone;
        internal bool Bypasses => Convention.Bypasses(Modifiers);

        internal Press Updated(SKPoint at, Option<Stylus> stylus, float slop, NodaTime.Duration now) {
            bool present = InputCoordinates.IsFinite(at);
            bool dragging = Dragged.IsSome || (present && at != From && InputCoordinates.IsFinite(From)
                && (slop is not > 0f || double.Hypot((double)at.X - From.X, (double)at.Y - From.Y) >= slop));
            Option<SKPoint> dragged = dragging ? Some(at) : None;
            Vector2 position = at;
            bool append = present && RecordsTrail && !Trail.Last.Exists(last => last.At == position && last.Stylus == stylus);
            return !present || (at == Pointer && dragged == Dragged && !append) ? this : this with {
                Pointer = at,
                Dragged = dragged,
                Trail = append ? Trail.Add(new StrokePoint(position, now) { Stylus = stylus }) : Trail,
            };
        }

        internal Option<Figure.Region> Enclosed(PlotFrame frame)
            => from dragged in Dragged
               from start in frame.At(From)
               from end in frame.At(dragged)
               let first = Spanned(frame.Plane, PhysicalAxis.Horizontal, start, end)
               let second = Spanned(frame.Plane, PhysicalAxis.Vertical, start, end)
               where first.IsSome || second.IsSome
               select new Figure.Region { First = first, Second = second };

        private static Option<AxisRange> Spanned(PlotPlane plane, PhysicalAxis along, Vector2 start, Vector2 end)
            => plane.Dimension(along).Bind(_ => AxisRange.Validated(along.Of(start), along.Of(end)).ToOption());
    }

    internal sealed record Scroll(SKPoint At, Vector2 Delta) : Gesture {
        public Vector2 Delta { get; init => field = InputCoordinates.Finite(value); } = InputCoordinates.Finite(Delta);
        internal bool Precise { get; init; }
        internal bool IsDirectionInvertedFromDevice { get; init; }
        internal Option<Vector2> AccumulatedDevice { get; init; }

        internal Vector2 DeviceDelta => AccumulatedDevice.IfNone(IsDirectionInvertedFromDevice ? -Delta : Delta);

        internal PhysicalAxis Along {
            get {
                Vector2 delta = DeviceDelta;
                return float.Abs(delta.X) > float.Abs(delta.Y) ? PhysicalAxis.Horizontal : PhysicalAxis.Vertical;
            }
        }
    }

    internal sealed record Magnify(SKPoint About, double LogScale) : Gesture {
        internal Magnify(InputEvent.Magnify input)
            : this(input.At, input.Amount is > -1f and < float.PositiveInfinity ? SpecialFunctions.Log1p(input.Amount) : 0d)
            => Modifiers = input.Modifiers;

        internal double Scale => double.Clamp(double.Exp(LogScale), double.Epsilon, double.MaxValue);
    }

    internal sealed record Rotate(SKPoint About, float Rotation) : Gesture {
        public float Rotation { get; init => field = InputCoordinates.Finite(value); } = InputCoordinates.Finite(Rotation);
    }

    internal sealed record Perform(InputAction Action) : Gesture;

    internal sealed record Text(InputEvent.TextInput Input) : Gesture(Input.Modifiers);

    internal sealed record EditText(TextEditCommand Command) : Gesture;

    public KeyModifiers Modifiers { get; init => field = value.Canonical; } = Modifiers.Canonical;
    internal ModifierConvention Convention { get; init; } = ModifierConvention.Current;
    internal Option<PaneTree> Tree { get; init; }

    internal Option<Scroll> Scrolling => this is Scroll scroll ? Some(scroll) : None;

    internal Option<Gesture> Accumulated(Gesture increment)
        => (this, increment) switch {
            (Scroll held, Scroll next) => held with {
                Delta = InputCoordinates.Added(held.Delta, next.Delta),
                AccumulatedDevice = Some(InputCoordinates.Added(held.DeviceDelta, next.DeviceDelta)),
                Precise = held.Precise || next.Precise,
            },
            (Magnify held, Magnify next) => held with { LogScale = held.LogScale + next.LogScale },
            (Rotate held, Rotate next) => held with { Rotation = InputCoordinates.Added(held.Rotation, next.Rotation) },
            (Gesture, Gesture) => None,
        };
}

internal sealed record Reply(Seq<IO<Unit>> Effects, Option<Track> Track) {
    internal bool ClearedEntering { get; init; }
}

internal sealed record Track(Func<Gesture, Reply> Moved, Func<Gesture, Seq<IO<Unit>>> Released, Func<Seq<IO<Unit>>> Cancelled) {
    internal CursorShape Cursor { get; init; } = CursorShape.Default;
    internal Option<Vector2> Detent { get; init; }
    internal Option<Figure> Preview { get; init; }
    internal Option<IO<Transfer>> Lifted { get; init; }
    internal Option<TextSession> Entering { get; init; }
}

internal sealed record HitTarget(PaneTree Tree, InteractionOwner Owner, Seq<Key> Hit) {
    internal Option<PlotFrame> Frame
        => from placed in Tree.At(Owner.Path)
           from frame in placed.Layout.Plotted(placed.Frame.Location)
               || (Owner.Interaction is Interaction.Drag ? Some(PlotPlane.Cartesian.Unit.In(placed.Frame)) : None)
           select placed.Place.Transform.IsIdentity ? frame : frame with { Matrix = frame.Matrix.PostConcat(placed.Place.Transform) };

    internal bool Hits(SKPoint at)
        => InputCoordinates.IsFinite(at)
            && HitMap.Unclipped(Tree, Owner.Path, at)
            && Tree.At(Owner.Path).Exists(placed => placed.Place.Local(at).Filter(InputCoordinates.IsFinite)
                .Exists(local => HitMap.HitAt(Tree, placed.Layout, placed.Place, local).Exists(path => path.StartsWith(Owner.Path))));

    internal Option<CursorShape> Cursor(SKPoint at) => InputCoordinates.IsFinite(at) ? Owner.Interaction.Cursor(this, at) : None;

    internal Option<Reply> Began(Gesture gesture)
        => (Owner.Interaction, gesture) switch {
            (Interaction.Press press, Gesture.Press) => press.Holding(Owner.Bounds, Hits),
            (Interaction.Choose choose, Gesture.Press press) => choose.Grasped(press, this),
            (Interaction.Trace trace, Gesture.Press press) => trace.Traced(press, this),
            (Interaction.Select select, Gesture.Press press) => select.Spanned(press, this),
            (Interaction.Enter enter, Gesture.Press press) => enter.Pressed(press, this),
            (Interaction.Chord or Interaction.Browse, Gesture.Press) => new Reply([], None),
            (Interaction.Drag drag, _) => drag.Grasped(gesture, this),
            (Interaction.Navigate navigate, _) => navigate.Grasped(gesture, this),
            (Interaction.Press or Interaction.Choose or Interaction.Trace or Interaction.Select or Interaction.Enter or Interaction.Chord or Interaction.Browse, _) => None,
        };

    internal Option<Reply> Performed(Interaction part, Gesture gesture)
        => (part, gesture) switch {
            (Interaction.Press press, Gesture.Perform perform) => press.Acted(perform.Action, Owner.Bounds).Map(static effect => new Reply([effect], None)),
            (Interaction.Choose choose, Gesture.Perform perform) => choose.Acted(perform, this),
            (Interaction.Select select, Gesture.Perform or Gesture.EditText) => select.Acted(gesture, this),
            (Interaction.Chord chord, Gesture.Perform { Action: var act }) when act == InputAction.Cancel => new Reply(chord.Dropped, None),
            (Interaction.Browse, Gesture.Perform { Action.Activates: true }) => new Reply([], None),
            (Interaction.Drag drag, _) => drag.Acted(gesture, this),
            (Interaction.Navigate navigate, _) => navigate.Acted(gesture, this),
            (Interaction.Enter enter, _) => enter.Edited(gesture, this),
            (Interaction.Press or Interaction.Choose or Interaction.Select or Interaction.Chord or Interaction.Browse or Interaction.Trace, _) => None,
        };
}

internal sealed record HoverState(PaneTree Tree, LayoutNode Layout, Seq<Seq<Key>> Hover, Option<SKPoint> Pointer, Option<Nearest> Nearest) {
    public Option<SKPoint> Pointer { get; init => field = InputCoordinates.OptionalFinite(value); } = InputCoordinates.OptionalFinite(Pointer);

    internal Option<Nearest> Near => Nearest.Filter(held => held.Plot == Layout.Path);

    internal Option<Vector2> Plotted
        => from pointer in Pointer
           where Hover.Exists(path => path.StartsWith(Layout.Path))
           from placed in Tree.At(Layout.Path)
           from local in placed.Place.Local(pointer).Filter(InputCoordinates.IsFinite)
           from frame in Layout.Plotted(placed.Frame.Location)
           from at in frame.At(local)
           select at;
}
