using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.Skia.Figures;
using Rasm.Skia.Hosting;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Typography;
using SkiaSharp;

namespace Rasm.Skia.Input;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record EventTarget {
    public sealed record Focused : EventTarget;

    public sealed record At(SKPoint Point) : EventTarget;

    public sealed record Element(Key Id) : EventTarget;

    public sealed record Surface : EventTarget;

    public Option<SKPoint> Location => this is At at ? InputCoordinates.OptionalFinite(at.Point) : None;

    public EventTarget Transformed(SKMatrix matrix)
        => this is At at && !matrix.IsIdentity && InputCoordinates.IsFinite(matrix)
            ? new At(InputCoordinates.Projected(Vector4.Transform((Vector2)at.Point, (SKMatrix44)matrix))) : this;
}

public sealed record Stylus(Fraction Pressure, Vector2 Tilt, bool Eraser) {
    public Vector2 Tilt { get; init => field = InputCoordinates.Finite(value); } = InputCoordinates.Finite(Tilt);
}

public readonly union AssignedValue(double, string, SelectionChange);

[SmartEnum]
public sealed partial class PointerButton {
    public static readonly PointerButton Primary = new(Touches.Press);
    public static readonly PointerButton Secondary = new(Touches.Menu);
    public static readonly PointerButton Auxiliary = new(Touches.Press);

    public Touches Takes { get; }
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

public closed record InputEvent {
    public closed record Located(EditPhase Phase, SKPoint At) : InputEvent;

    public sealed record Pointer(EditPhase Phase, SKPoint At, PointerButton Button, int Clicks) : Located(Phase, At) {
        public int Clicks { get; init => field = int.Max(0, value); } = int.Max(0, Clicks);
        public Option<Stylus> Stylus { get; init; }
    }

    public sealed record Hover(Option<SKPoint> At) : InputEvent {
        public Option<SKPoint> At { get; init => field = InputCoordinates.OptionalFinite(value); } = InputCoordinates.OptionalFinite(At);
    }

    public sealed record Scroll(EditPhase Phase, SKPoint At, Vector2 Delta) : Located(Phase, At) {
        public Vector2 Delta { get; init => field = InputCoordinates.Finite(value); } = InputCoordinates.Finite(Delta);
        public bool Coasting { get; init; }
        public bool Precise { get; init; }
        public bool IsDirectionInvertedFromDevice { get; init; }

        public Vector2 DeviceDelta => IsDirectionInvertedFromDevice ? -Delta : Delta;

        public EditPhase EffectivePhase => Phase == EditPhase.Step && Coasting ? EditPhase.Preview : Phase;
    }

    public sealed record Magnify(EditPhase Phase, SKPoint At, float Amount) : Located(Phase, At);

    public sealed record Rotate(EditPhase Phase, SKPoint At, float Radians) : Located(Phase, At) {
        public float Radians { get; init => field = InputCoordinates.Finite(value); } = InputCoordinates.Finite(Radians);
    }

    public closed record Keystroke(KeyEquivalent Key) : InputEvent {
        public KeyEquivalent CanonicalKey => Key.Canonical;
    }

    public sealed record Pressed(KeyEquivalent Key) : Keystroke(Key) {
        public bool Repeated { get; init; }
    }

    public sealed record Released(KeyEquivalent Key) : Keystroke(Key);

    public closed record TextInput : InputEvent {
        public Option<(int Start, int End)> Replaced { get; init; }
        public Option<Key> Field { get; init; }
        public Option<int> Revision { get; init; }
    }

    public sealed record Composed(TextSelection Marked) : TextInput {
        public Seq<ImeClause> Clauses { get; init; }
        public Option<CaretAffinity> Affinity { get; init; }

        public Composed(string marked, int caret) : this(new TextSelection(marked).WithCaret(caret)) { }
    }

    public sealed record Inserted(string Text) : TextInput {
        public bool Unmark { get; init; }
    }

    public sealed record Unfocused : InputEvent;

    public sealed record FocusRequested(Key Element) : InputEvent;

    public sealed record SelectText(Key Element, int Start, int End) : InputEvent {
        public Option<int> Revision { get; init; }
        public Option<CaretAffinity> Affinity { get; init; }
    }

    public sealed record ScrollPosition(Key Element, Fraction Position) : InputEvent;

    public sealed record Assign(Key Element, AssignedValue Value) : InputEvent;

    public sealed record Drop(EditPhase Phase, SKPoint At, DataTransfer Transfer) : Located(Phase, At);

    public sealed record Perform(InputAction Action, EventTarget Target) : InputEvent;

    public sealed record Invoke(Key Element, Key Command) : InputEvent;

    public sealed record Pasted(DataTransfer Transfer, uint Request) : InputEvent;

    public sealed record Picked(Key Field, Option<string> Path) : InputEvent;

    public KeyModifiers Modifiers { get; init => field = value.Canonical; }

    public Option<SKPoint> Location
        => this switch {
            Located located => InputCoordinates.OptionalFinite(located.At),
            Hover hover => hover.At,
            Perform perform => perform.Target.Location,
            Keystroke or TextInput or Unfocused or FocusRequested
                or SelectText or ScrollPosition or Assign or Invoke or Pasted or Picked => None,
        };

    public InputEvent Transformed(SKMatrix matrix) {
        Matrix4x4 transform = (SKMatrix44)matrix;
        return matrix.IsIdentity || !InputCoordinates.IsFinite(matrix)
            ? this
            : this switch {
                Located located => Reproject(located, Vector4.Transform((Vector2)located.At, transform)),
                Hover hover => hover with { At = hover.At.Map(at => InputCoordinates.Projected(Vector4.Transform((Vector2)at, transform))) },
                Perform { Target: EventTarget.At } perform => perform with { Target = perform.Target.Transformed(matrix) },
                Keystroke or TextInput or Unfocused or FocusRequested
                    or SelectText or ScrollPosition or Assign or Perform or Invoke or Pasted or Picked => this,
            };

        Located Reproject(Located located, Vector4 origin) {
            SKPoint at = InputCoordinates.Projected(origin);
            return (located, Figure.Placeable(at)) switch {
                (Scroll scroll, true) => scroll with { At = at, Delta = InputCoordinates.ProjectedVector(transform, origin, scroll.Delta, !scroll.Precise) },
                (Pointer pointer, true) => pointer with {
                    At = at,
                    Stylus = pointer.Stylus.Map(pen => pen with { Tilt = InputCoordinates.ProjectedVector(transform, origin, pen.Tilt, keepLength: true) }),
                },
                (Rotate rotate, true) => rotate with { At = at, Radians = (double)transform.GetDeterminant() * origin.W < 0d ? -rotate.Radians : rotate.Radians },
                (Pointer or Scroll or Rotate, false) or (Magnify or Drop, _) => located with { At = at },
            };
        }
    }

    public InputEvent Translated(SKPoint offset) => Transformed(SKMatrix.CreateTranslation(offset.X, offset.Y));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class InputCoordinates {
    internal static float Finite(float value) => float.IsFinite(value) ? value : 0f;

    internal static Vector2 Finite(Vector2 vector) => new(Finite(vector.X), Finite(vector.Y));

    internal static bool IsFinite(SKMatrix matrix)
        => float.IsFinite(matrix.ScaleX) && float.IsFinite(matrix.SkewX) && float.IsFinite(matrix.TransX)
            && float.IsFinite(matrix.SkewY) && float.IsFinite(matrix.ScaleY) && float.IsFinite(matrix.TransY)
            && float.IsFinite(matrix.Persp0) && float.IsFinite(matrix.Persp1) && float.IsFinite(matrix.Persp2);

    internal static Option<SKPoint> OptionalFinite(Option<SKPoint> point) => point.Filter(static at => Figure.Placeable(at));

    internal static float Added(float held, float delta) => (float)double.Clamp((double)held + delta, float.MinValue, float.MaxValue);

    internal static Vector2 Added(Vector2 held, Vector2 delta) => new(Added(held.X, delta.X), Added(held.Y, delta.Y));

    internal static SKPoint Projected(Vector4 point) => point.W is not 0f and > float.NegativeInfinity and < float.PositiveInfinity
        ? new(point.X / point.W, point.Y / point.W) : new(float.NaN, float.NaN);

    internal static Vector2 ProjectedVector(Matrix4x4 matrix, Vector4 origin, Vector2 vector, bool keepLength) {
        Vector4 tangent = Vector4.Transform(new Vector4(vector, 0f, 0f), matrix);
        double x = (tangent.X - (double)origin.X / origin.W * tangent.W) / origin.W;
        double y = (tangent.Y - (double)origin.Y / origin.W * tangent.W) / origin.W;
        double scale = keepLength && double.Hypot(x, y) is > 0d and < double.PositiveInfinity and var length
            ? double.Hypot(vector.X, vector.Y) / length : 1d;
        return new((float)(x * scale), (float)(y * scale));
    }
}
