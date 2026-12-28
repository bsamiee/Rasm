using System.ComponentModel;
using System.Numerics;
using Rasm.Editing;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Typography;
using SkiaSharp;

namespace Rasm.Skia.Hosting;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class PointerButton {
    public static readonly PointerButton Primary = new(Touches.Press);
    public static readonly PointerButton Secondary = new(Touches.Menu);
    public static readonly PointerButton Auxiliary = new(Touches.Press);

    public Touches Takes { get; }
}

[Description("What a person does to the panes, with points in the coordinates of the stage")]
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

        internal EditPhase EffectivePhase => Phase == EditPhase.Step && Coasting ? EditPhase.Preview : Phase;
    }

    public sealed record Magnify(EditPhase Phase, SKPoint At, float Amount) : Located(Phase, At);

    public sealed record Rotate(EditPhase Phase, SKPoint At, float Radians) : Located(Phase, At) {
        public float Radians { get; init => field = InputCoordinates.Finite(value); } = InputCoordinates.Finite(Radians);
    }

    public sealed record Drop(EditPhase Phase, SKPoint At, DataTransfer Transfer) : Located(Phase, At);

    public sealed record Pressed(KeyEquivalent Key) : InputEvent {
        public bool Repeated { get; init; }
    }

    public sealed record Released(KeyEquivalent Key) : InputEvent;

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

    [Description("The keyboard went to something outside the panes")]
    public sealed record Unfocused : InputEvent;

    [Description("The window of a pane was closed from outside the pane")]
    public sealed record Closed : InputEvent;

    [Description("An action at a point, or without one on what has the keyboard")]
    public sealed record Perform(InputAction Action) : InputEvent {
        public Option<SKPoint> At { get; init; }
    }

    [Description("What assistive technology asks of an element. AccessibilityNode, AccessibilityTree and NavigableText make it")]
    public sealed record Act(Key Element, AccessibilityAction Action) : InputEvent;

    public KeyModifiers Modifiers { get; init => field = value & KeyModifiers.All; }

    [Description("The pane that got the event, where the host knows it. Stated, it wins over what stands on top at the point")]
    public Option<Key> Pane { get; init; }

    public Option<SKPoint> Location
        => this switch {
            Located located => InputCoordinates.OptionalFinite(located.At),
            Hover hover => hover.At,
            Perform perform => InputCoordinates.OptionalFinite(perform.At),
            Pressed or Released or TextInput or Unfocused or Closed or Act => None,
        };

    [Description("The same event where the panes are drawn through a matrix, given its inverse")]
    public InputEvent Transformed(SKMatrix matrix) {
        Matrix4x4 transform = (SKMatrix44)matrix;
        return matrix.IsIdentity || !InputCoordinates.IsFinite(matrix)
            ? this
            : this switch {
                Located located => Reproject(located, Vector4.Transform((Vector2)located.At, transform)),
                Hover hover => hover with { At = hover.At.Map(Placed) },
                Perform perform => perform with { At = perform.At.Map(Placed) },
                Pressed or Released or TextInput or Unfocused or Closed or Act => this,
            };

        SKPoint Placed(SKPoint at) => InputCoordinates.Projected(Vector4.Transform((Vector2)at, transform));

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
