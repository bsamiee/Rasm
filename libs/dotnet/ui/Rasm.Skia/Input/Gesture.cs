using System.Numerics;
using MathNet.Numerics;
using Rasm.Editing;
using Rasm.Skia.Figures;
using Rasm.Skia.Hosting;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
using SkiaSharp;

namespace Rasm.Skia.Input;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record Gesture(KeyModifiers Modifiers = KeyModifiers.None) {
    internal sealed record Press(SKPoint From, Option<SKPoint> Dragged, PointerButton Button, int Clicks) : Gesture {
        internal SKPoint Pointer { get; init; } = From;
        internal Seq<PointerPoint> Trail { get; init; }
        internal bool RecordsTrail { get; init; } = true;
        internal Vector2 Scrolled { get; init => field = InputCoordinates.Finite(value); }
        internal bool Ended { get; init; }

        internal SKPoint At => Dragged.IfNone(From);
        internal bool Clicked => Ended && Dragged.IsNone;
        internal bool Bypasses => Convention.Bypasses(Modifiers);

        internal Press Updated(SKPoint at, Option<Stylus> stylus, float slop, NodaTime.Duration now) {
            bool present = Figure.Placeable(at);
            bool dragging = Dragged.IsSome || (present && at != From && Figure.Placeable(From)
                && (slop is not > 0f || double.Hypot((double)at.X - From.X, (double)at.Y - From.Y) >= slop));
            Option<SKPoint> dragged = dragging ? Some(at) : None;
            Vector2 position = at;
            bool append = present && RecordsTrail && !Trail.Last.Exists(last => last.At == position && last.Stylus == stylus);
            return !present || (at == Pointer && dragged == Dragged && !append) ? this : this with {
                Pointer = at,
                Dragged = dragged,
                Trail = append ? Trail.Add(new PointerPoint(position, now) { Stylus = stylus }) : Trail,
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
        internal bool Coasting { get; init; }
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

    internal ModifierConvention Convention { get; init; } = ModifierConvention.Current;
    internal Option<PaneTree> Tree { get; init; }

    internal KeyModifiers SelectionModifiers => Convention.IsCommand(Modifiers) ? KeyModifiers.Primary
        : Convention.ExtendsSelection(Modifiers) ? KeyModifiers.Shift : KeyModifiers.None;

    internal Option<Scroll> Scrolling => this is Scroll scroll ? Some(scroll) : None;

    internal Option<Gesture> Accumulated(Gesture increment)
        => (this, increment) switch {
            (Scroll held, Scroll next) => held with {
                Delta = InputCoordinates.Added(held.Delta, next.Delta),
                AccumulatedDevice = Some(InputCoordinates.Added(held.DeviceDelta, next.DeviceDelta)),
                Precise = held.Precise || next.Precise,
                Coasting = next.Coasting,
            },
            (Magnify held, Magnify next) => held with { LogScale = held.LogScale + next.LogScale },
            (Rotate held, Rotate next) => held with { Rotation = InputCoordinates.Added(held.Rotation, next.Rotation) },
            (Gesture, Gesture) => None,
        };
}

internal sealed record Reply(Seq<IO<Unit>> Effects, Option<Track> Track = default) {
    internal Option<IO<DataTransfer>> Copied { get; init; }
    internal Option<TextSession> Entering { get; init; }
    internal Option<Key> FinishedEditing { get; init; }
}

internal sealed record Track {
    internal Func<Gesture, Option<Reply>> Step { get; init; } = static _ => None;
    internal Func<Gesture, Seq<IO<Unit>>> Released { get; init; } = static _ => [];
    internal Func<Seq<IO<Unit>>> Cancelled { get; init; } = static () => [];
    internal CursorShape Cursor { get; init; } = CursorShape.Default;
    internal Option<Vector2> Detent { get; init; }
    internal Option<Figure> Preview { get; init; }
    internal Option<(Seq<Key> Keys, Lift Source)> Lifted { get; init; }

    internal Reply Moved(Gesture gesture) => Step(gesture).IfNone(() => new Reply([], Some(this)));
}

internal sealed record HitTarget(PaneTree Tree, InteractionOwner Owner, Seq<Key> Hit, Option<TextSession> Editing = default) {
    internal Option<PlotFrame> Frame
        => from placed in Tree.At(Owner.Path)
           from frame in placed.Layout.Plotted(placed.Frame.Location)
               || (Owner.Interaction is Interaction.Drag ? Some(PlotPlane.Cartesian.Unit.In(placed.Frame)) : None)
           select placed.Place.Transform.IsIdentity ? frame : frame with { Matrix = frame.Matrix.PostConcat(placed.Place.Transform) };

    internal Option<CursorShape> Cursor(SKPoint at) => Figure.Placeable(at) ? Owner.Interaction.Cursor(this, at) : None;
}

internal sealed record HoverState(PaneTree Tree, LayoutNode Layout, Seq<Seq<Key>> Hover, Option<SKPoint> Pointer, Option<Nearest> Nearest) {
    public Option<SKPoint> Pointer { get; init => field = InputCoordinates.OptionalFinite(value); } = InputCoordinates.OptionalFinite(Pointer);

    internal Option<Nearest> Near => Nearest.Filter(held => held.Plot == Layout.Path);

    internal Option<Vector2> Plotted
        => from pointer in Pointer
           where Hover.Exists(path => path.StartsWith(Layout.Path))
           from placed in Tree.At(Layout.Path)
           from local in placed.Place.Local(pointer).Filter(static point => Figure.Placeable(point))
           from frame in Layout.Plotted(placed.Frame.Location)
           from at in frame.At(local)
           select at;
}
