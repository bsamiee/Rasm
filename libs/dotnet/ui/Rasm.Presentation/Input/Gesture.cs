using System.Numerics;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Mounting;
using Rasm.Presentation.Parts;
using Rasm.Presentation.Plotting;
using Rasm.Presentation.Typography;
using SkiaSharp;

namespace Rasm.Presentation.Input;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record TextEditCommand {
    internal sealed record Move(TextMove Direction, bool Extend) : TextEditCommand;

    internal sealed record Selection(int Start, int End) : TextEditCommand {
        internal TextSelection Within(TextSelection text) {
            Seq<int> boundaries = Shaping.GraphemeBreaks(text.Text);
            int first = int.Min(Start, End);
            int last = int.Max(Start, End);
            int lower = boundaries.Rev().Find(boundary => boundary <= first).IfNone(0);
            int upper = first == last ? lower : boundaries.Find(boundary => boundary >= last).IfNone(text.Length);
            return text.WithRange(lower, upper, CaretAffinity.Trailing);
        }
    }

    internal sealed record Delete(bool Forward, bool ByWord, bool ToLineEnd) : TextEditCommand;

    internal sealed record Undo : TextEditCommand;

    internal sealed record Redo : TextEditCommand;

    internal sealed record Settle(bool Commit) : TextEditCommand;

    internal sealed record Suggest(string Text) : TextEditCommand;
}

internal closed record Gesture {
    internal KeyModifiers Modifiers { get; init; }

    internal Option<Scroll> Scrolling
        => this switch {
            Scroll scroll => scroll,
            Press or Magnify or Rotate or Perform or Typed or Composing or EditText => None,
        };

    internal Option<Gesture> Accumulated(Gesture increment)
        => (this, increment) switch {
            (Scroll held, Scroll next) => next with { Delta = held.Delta + next.Delta },
            (Magnify held, Magnify next) => next with { Magnification = (1f + held.Magnification) * (1f + next.Magnification) - 1f },
            (Rotate held, Rotate next) => next with { Rotation = held.Rotation + next.Rotation },
            (Gesture, Gesture) => None,
        };

    internal sealed record Press(SKPoint From, Option<SKPoint> Dragged, PointerButton Button, int Clicks) : Gesture {
        internal SKPoint At => Dragged.IfNone(From);
        internal SKPoint Pointer { get; init; } = From;
        internal Seq<StrokePoint> Trail { get; init; }
        internal Vector2 Scrolled { get; init; }
        internal bool Ended { get; init; }
        internal bool Clicked => Ended && Dragged.IsNone;
        internal bool Bypasses => Modifiers.HasFlag(KeyModifiers.Option);

        internal Press Updated(SKPoint at, Option<Stylus> stylus, float slop, NodaTime.Duration now)
            => (Dragged.IsSome || SKPoint.Distance(at, From) >= slop) switch {
                true => this with { Pointer = at, Dragged = Some(at), Trail = Trail.Add(new StrokePoint(new Vector2(at.X, at.Y), now) { Stylus = stylus }) },
                false => this with { Pointer = at },
            };

        internal Option<Figure.Region> Enclosed(PlotFrame frame)
            => from dragged in Dragged
               from start in frame.At(From)
               from end in frame.At(dragged)
               select new Figure.Region { First = Spanned(frame.Plane, PhysicalAxis.Horizontal, start, end), Second = Spanned(frame.Plane, PhysicalAxis.Vertical, start, end) };

        private static Option<AxisRange> Spanned(PlotPlane plane, PhysicalAxis along, Vector2 start, Vector2 end)
            => plane.Dimension(along).Bind(_ => AxisRange.Validated(along.Of(start), along.Of(end)).ToOption());
    }

    internal sealed record Scroll(SKPoint At, Vector2 Delta) : Gesture {
        internal bool Precise { get; init; }
        internal bool IsDirectionInvertedFromDevice { get; init; }

        internal Vector2 DeviceDelta => IsDirectionInvertedFromDevice ? -Delta : Delta;

        internal PhysicalAxis Along => float.Abs(Delta.X) > float.Abs(Delta.Y) ? PhysicalAxis.Horizontal : PhysicalAxis.Vertical;
    }

    internal sealed record Magnify(SKPoint About, float Magnification) : Gesture;

    internal sealed record Rotate(SKPoint About, float Rotation) : Gesture;

    internal sealed record Perform(Act Act) : Gesture;

    internal sealed record Typed(string Text, Option<(int Start, int End)> Replaced) : Gesture {
        internal Option<Key> Field { get; init; }
        internal Option<int> Revision { get; init; }
        internal bool Unmark { get; init; }
        internal bool Pasted { get; init; }
        internal bool Assigned { get; init; }
    }

    internal sealed record Composing(TextSelection Marked, Option<(int Start, int End)> Replaced) : Gesture {
        internal Option<Key> Field { get; init; }
        internal Option<int> Revision { get; init; }
        internal Seq<ImeClause> Clauses { get; init; }
        internal Option<CaretAffinity> Affinity { get; init; }
    }

    internal sealed record EditText(TextEditCommand Command) : Gesture;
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

internal sealed record HitTarget(PaneTree Tree, PartOwner Owner, Seq<Key> Hit) {
    private static readonly Track s_cursorFallback = new(static _ => new Reply([], None), static _ => [], static () => []);

    internal Option<PlotFrame> Frame => Owner.Layout.Plotted(Owner.Bounds.Location) || (Owner.Part is Part.Drag ? Some(PlotPlane.Cartesian.Unit.In(Owner.Bounds)) : None);

    internal bool Hits(SKPoint at)
        => Owner.Layout.View.Traced.IsNone ? Owner.Bounds.Contains(at) : Tree.At(Owner.Path)
            .Exists(placed => placed.Place.Local(at).Exists(local => HitMap.HitAt(Tree, placed.Layout, placed.Place, local).IsSome));

    internal Option<CursorShape> Cursor(SKPoint at, KeyModifiers modifiers)
        => Owner.Part.Cursor(this, at, modifiers);

    internal Option<Reply> Began(Gesture gesture)
        => gesture is Gesture.Press { Trail.IsEmpty: true } probe
            ? Cursor(probe.From, probe.Modifiers).Map(static cursor => new Reply([], Some(s_cursorFallback with { Cursor = cursor })))
            : (Owner.Part, gesture) switch {
                (Part.Press press, Gesture.Press) => press.Holding(Owner.Bounds, Hits),
                (Part.Choose choose, Gesture.Press press) => choose.Grasped(press, this),
                (Part.Trace trace, Gesture.Press press) => trace.Traced(press, this),
                (Part.Select select, Gesture.Press press) => select.Spanned(press, this),
                (Part.Enter enter, Gesture.Press press) => enter.Pressed(press, this),
                (Part.Chord or Part.Browse, Gesture.Press) => new Reply([], None),
                (Part.Drag drag, _) => drag.Grasped(gesture, this),
                (Part.Navigate navigate, _) => navigate.Grasped(gesture, this),
                (Part.Press or Part.Choose or Part.Trace or Part.Select or Part.Enter or Part.Chord or Part.Browse, _) => None,
            };

    internal Option<Reply> Performed(Part part, Gesture gesture)
        => (part, gesture) switch {
            (Part.Press press, Gesture.Perform perform) => press.Acted(perform.Act, Owner.Bounds).Map(static effect => new Reply([effect], None)),
            (Part.Choose choose, Gesture.Perform perform) => choose.Acted(perform, this),
            (Part.Select select, Gesture.Perform or Gesture.EditText) => select.Acted(gesture, this),
            (Part.Chord chord, Gesture.Perform { Act: var act }) when act == Act.Cancel => new Reply(chord.Dropped, None),
            (Part.Browse, Gesture.Perform { Act.Activates: true }) => new Reply([], None),
            (Part.Drag drag, _) => drag.Acted(gesture, this),
            (Part.Navigate navigate, _) => navigate.Acted(gesture, this),
            (Part.Enter enter, _) => enter.Edited(gesture, this),
            (Part.Press or Part.Choose or Part.Select or Part.Chord or Part.Browse or Part.Trace, _) => None,
        };
}

internal sealed record HoverState(PaneTree Tree, LayoutNode Layout, Seq<Seq<Key>> Hover, Option<SKPoint> Pointer, Option<Nearest> Nearest) {
    internal Option<Nearest> Near => Nearest.Filter(held => held.Plot == Layout.Path);

    internal Option<Vector2> Plotted
        => from pointer in Pointer
           where Hover.Exists(path => path.StartsWith(Layout.Path))
           from bounds in Tree.Frame(Layout.Path)
           from frame in Layout.Plotted(bounds.Location)
           from at in frame.At(pointer)
           select at;
}

[SmartEnum]
public sealed partial class CursorShape {
    public static readonly CursorShape Default = new();
    public static readonly CursorShape Pointer = new();
    public static readonly CursorShape Text = new();
    public static readonly CursorShape Crosshair = new();
    public static readonly CursorShape Move = new();
    public static readonly CursorShape Grab = new();
    public static readonly CursorShape Grabbing = new();
    public static readonly CursorShape ColumnResize = new();
    public static readonly CursorShape RowResize = new();
    public static readonly CursorShape NotAllowed = new();

    public static CursorShape Resizing(PhysicalAxis along) => along.Map(horizontal: ColumnResize, vertical: RowResize);
}
