using System.ComponentModel;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Input;
using Rhino;

namespace Rasm.RhinoCommon.Widgets.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A number the viewport works out again in every frame from values, places on screen, the pointer and held keys")]
public closed record Scalar {
    internal sealed record Constant(double Amount) : Scalar;
    internal sealed record Read(Bound Of, int Component) : Scalar {
        internal rhino_operation_kind Kind { get; init; } = rhino_operation_kind.component;
    }
    internal sealed record Placed(WidgetPart Of, int Axis) : Scalar;
    internal sealed record Projected(WidgetPart Of, int Axis) : Scalar;
    internal sealed record Pane(Key Owner, Key Control, UnitPoint At, int Axis) : Scalar;
    internal sealed record ViewportPoint(UnitPoint At, int Axis) : Scalar;
    internal sealed record ViewportPlace(UnitPoint At, int Axis) : Scalar;
    internal sealed record PointAt(WidgetPart Of) : Scalar;
    internal sealed record Proximity(WidgetPart Of) : Scalar {
        internal Option<ScalarPoint> At { get; init; }
    }
    internal sealed record State(WidgetPart Of, WidgetStyleState Test) : Scalar;
    internal sealed record StateWeight(WidgetPart Of, params Seq<WidgetStyleState> States) : Scalar;
    internal sealed record Seen(WidgetPart Of) : Scalar;
    internal sealed record Taken(WidgetPart First, WidgetPart Second) : Scalar;
    internal sealed record Applied(rhino_operation_kind Operation, Scalar Left, Scalar Right) : Scalar;
    internal sealed record Uniform(rhino_operation_kind Kind, KeyModifiers Modifiers) : Scalar;

    [Description("Size at which the display mode of the viewport draws a point")]
    public static Scalar PointSize { get; } = new Uniform(rhino_operation_kind.point_size, KeyModifiers.None);

    [Description("1 while every one of the keys is held, 0 otherwise")]
    public static Scalar Held(KeyModifiers modifiers) => new Uniform(rhino_operation_kind.modifier, modifiers);

    // --- [CONVERSIONS]

    private static readonly Scalar s_zero = new Constant(0d);
    private static readonly Scalar s_one = new Constant(1d);

    public static implicit operator Scalar(double value)
        => value switch {
            0d when double.IsPositive(value) => s_zero,
            1d => s_one,
            _ => new Constant(value),
        };

    public static implicit operator Scalar(Bound<double> value) => new Read(value, 0);

    public static implicit operator Scalar(Bound<int> value) => new Read(value, 0);

    public static implicit operator Scalar(Bound<bool> value) => new Read(value, 0);

    // --- [OPERATORS]

    private static Scalar Folded(rhino_operation_kind operation, Scalar left, Scalar right)
        => (operation, left, right) switch {
            (_, Constant { Amount: var first }, Constant { Amount: var second }) when Calculated(operation, first, second) is var value && double.IsFinite(value) => value,
            (rhino_operation_kind.add, Constant { Amount: 0d }, _) or (rhino_operation_kind.multiply, Constant { Amount: 1d }, _) => right,
            (rhino_operation_kind.add or rhino_operation_kind.subtract, _, Constant { Amount: 0d }) => left,
            (rhino_operation_kind.multiply or rhino_operation_kind.divide or rhino_operation_kind.power, _, Constant { Amount: 1d }) => left,
            (rhino_operation_kind.multiply or rhino_operation_kind.cosine or rhino_operation_kind.sine, Constant { Amount: 0d }, _)
                or (rhino_operation_kind.multiply, _, Constant { Amount: 0d }) => s_zero,
            (rhino_operation_kind.cosine or rhino_operation_kind.sine, _, Constant { Amount: var angle }) when double.IsFinite(angle) => left * Calculated(operation, 1d, angle),
            (rhino_operation_kind.minimum or rhino_operation_kind.maximum, _, _) when ReferenceEquals(left, right) => left,
            (rhino_operation_kind.add, _, _) when ReferenceEquals(left, right) => 2d * left,
            _ => new Applied(operation, left, right),
        };

    public static Scalar operator +(Scalar left, Scalar right) => Folded(rhino_operation_kind.add, left, right);

    public static Scalar operator -(Scalar left, Scalar right) => Folded(rhino_operation_kind.subtract, left, right);

    public static Scalar operator -(Scalar value) => 0d - value;

    public static Scalar operator *(Scalar left, Scalar right) => Folded(rhino_operation_kind.multiply, left, right);

    public static Scalar operator /(Scalar left, Scalar right) => Folded(rhino_operation_kind.divide, left, right);

    public static Scalar operator <(Scalar left, Scalar right) => Folded(rhino_operation_kind.less, left, right);

    public static Scalar operator >(Scalar left, Scalar right) => right < left;

    public static Scalar operator <=(Scalar left, Scalar right) => 1d - (right < left);

    public static Scalar operator >=(Scalar left, Scalar right) => right <= left;

    public Scalar Power(Scalar exponent) => Folded(rhino_operation_kind.power, this, exponent);

    public Scalar Logarithm(Scalar @base) => Folded(rhino_operation_kind.logarithm, this, @base);

    public Scalar Min(Scalar other) => Folded(rhino_operation_kind.minimum, this, other);

    public Scalar Max(Scalar other) => Folded(rhino_operation_kind.maximum, this, other);

    public Scalar Is(Scalar other) => Folded(rhino_operation_kind.equal, this, other);

    internal static bool Equal(double left, double right)
        => left == right || (double.Abs(left - right) is < double.PositiveInfinity and var gap
            && gap <= double.Max(RhinoMath.ZeroTolerance, double.Abs(left) * RhinoMath.SqrtEpsilon + double.Abs(right) * RhinoMath.SqrtEpsilon));

    public Scalar Choose(Scalar then, Scalar otherwise)
        => (this, then, otherwise) switch {
            (Constant { Amount: 0d }, _, _) => otherwise,
            (Constant { Amount: 1d }, _, _) => then,
            _ when ReferenceEquals(then, otherwise) => then,
            (_, Constant { Amount: var end }, Constant { Amount: var start }) when end - start is var span && double.IsFinite(span) && start + span == end => start + this * span,
            (_, Constant { Amount: var end }, Constant { Amount: var start }) when start == -end => (2d * this - 1d) * end,
            _ => this * then + (1d - this) * otherwise,
        };

    public Scalar Cosine(Scalar angle) => Folded(rhino_operation_kind.cosine, this, angle);

    public Scalar Sine(Scalar angle) => Folded(rhino_operation_kind.sine, this, angle);

    public Scalar Arctangent(Scalar x) => Folded(rhino_operation_kind.arctangent, this, x);

    public Scalar Oscillate(Scalar from, Scalar to) {
        Scalar weight = this is Constant { Amount: var turns }
            ? 0.5d + 0.5d * double.CosPi(2d * (turns % 1d))
            : 0.5d + ((Scalar)0.5d).Cosine(this * double.Tau);
        return weight.Choose(from, to);
    }

    // --- [EVALUATION]

    private static double Calculated(rhino_operation_kind operation, double left, double right)
        => operation switch {
            rhino_operation_kind.add => left + right,
            rhino_operation_kind.subtract => left - right,
            rhino_operation_kind.multiply => left * right,
            rhino_operation_kind.divide => left / right,
            rhino_operation_kind.power => double.Pow(left, right),
            rhino_operation_kind.logarithm => double.Log(left) / double.Log(right),
            rhino_operation_kind.minimum => double.MinNumber(left, right),
            rhino_operation_kind.maximum => double.MaxNumber(left, right),
            rhino_operation_kind.less => left < right ? 1d : 0d,
            rhino_operation_kind.equal => Equal(left, right) ? 1d : 0d,
            rhino_operation_kind.cosine => left * double.Cos(right),
            rhino_operation_kind.sine => left * double.Sin(right),
            rhino_operation_kind.arctangent => double.Atan2(left, right),
            rhino_operation_kind.constant or rhino_operation_kind.component or rhino_operation_kind.initial or rhino_operation_kind.requested or rhino_operation_kind.placed
                or rhino_operation_kind.point_at or rhino_operation_kind.state or rhino_operation_kind.seen or rhino_operation_kind.modifier or rhino_operation_kind.point_size
                or rhino_operation_kind.screen or rhino_operation_kind.proximity or rhino_operation_kind.taken or rhino_operation_kind.projected or rhino_operation_kind.viewport_point
                or rhino_operation_kind.state_weight or rhino_operation_kind.viewport_place => double.NaN,
        };

    internal double Value(ScalarScope scope) {
        return Evaluate(this);

        double Evaluate(Scalar scalar, (Scalar? Source, double Value) known = default) => scalar switch {
            _ when ReferenceEquals(scalar, known.Source) => known.Value,
            Constant { Amount: var value } => value,
            Read read => scope.Read(read),
            Pane pane => scope.Place(scope.Control(pane.Owner, pane.Control, pane.At))[pane.Axis],
            ViewportPoint point => scope.Viewport(point.At)[point.Axis],
            ViewportPlace place => scope.Place(scope.Viewport(place.At))[place.Axis],
            Placed { Of: var part, Axis: var axis } => scope.Placed(scope, part, axis),
            Projected { Of: var part, Axis: var axis } => scope.Projected(part, axis),
            Proximity { Of: var part, At: var at } => at.Match(
                Some: point => scope.ProximityAt(part, point.Value(scope)),
                None: () => scope.Proximity(part)),
            PointAt { Of: var part } => scope.PointAt(part),
            State { Of: var part, Test: var state } => (state == WidgetStyleState.Hover || state == WidgetStyleState.Focused
                ? scope.In(part, state) : scope.Resolved(part) == Some(state)) ? 1d : 0d,
            StateWeight { Of: var part, States: var states } => states.Exists(state => state == WidgetStyleState.Focused
                ? scope.In(part, state) : scope.Resolved(part) == Some(state)) ? 1d : 0d,
            Seen { Of: var part } => scope.Seen(part),
            Taken { First: var first, Second: var second } => scope.Taken(first, second),
            Applied applied => Combined(applied, known),
            Uniform { Kind: rhino_operation_kind.point_size } => scope.PointSize,
            Uniform { Modifiers: var modifiers } => modifiers is not KeyModifiers.None && scope.Held().HasFlag(modifiers) ? 1d : 0d,
        };

        double Combined(Applied applied, (Scalar? Source, double Value) known) {
            double first = Evaluate(applied.Left, known);
            return Calculated(applied.Operation, first, Evaluate(applied.Right, applied.Left is Constant ? known : (applied.Left, first)));
        }
    }
}

public sealed record ScalarPoint(Scalar X, Scalar Y, Scalar Z) {
    [Description("A place over a control of the panel beside the widget, as far from the eye as the part that reads it")]
    public static ScalarPoint AtPane(Key pane, Key control, UnitPoint at) => new(new Scalar.Pane(pane, control, at, 0), new Scalar.Pane(pane, control, at, 1), new Scalar.Pane(pane, control, at, 2));

    [Description("A share of the viewport from its top left that holds still while the camera moves. A facing part with its origin there is pinned to the view and laid out from it in points, y up")]
    public static ScalarPoint AtViewport(UnitPoint at) => new(new Scalar.ViewportPlace(at, 0), new Scalar.ViewportPlace(at, 1), new Scalar.ViewportPlace(at, 2));

    public static ScalarPoint Origin { get; } = Point3d.Origin;

    public static implicit operator ScalarPoint(Point3d at) => new(at.X, at.Y, at.Z);

    public static implicit operator ScalarPoint(Bound<Point3d> at) => new(new Scalar.Read(at, 0), new Scalar.Read(at, 1), new Scalar.Read(at, 2));

    public static ScalarPoint operator +(ScalarPoint place, Vector3d by) => new(place.X + by.X, place.Y + by.Y, place.Z + by.Z);

    public static ScalarPoint On(Plane plane, Scalar x, Scalar y) => On(plane, x, y, 0d);

    public static ScalarPoint On(Plane plane, Scalar x, Scalar y, Scalar z) => ((ScalarPoint)plane.Origin).Offset(plane, x, y, z);

    public static ScalarPoint Polar(Plane plane, Scalar radius, Scalar angle) => ((ScalarPoint)plane.Origin).Around(plane, radius, angle);

    [Description("Where a part stands, in the frame of the part that reads it")]
    public static ScalarPoint Of(WidgetPart part) => new(new Scalar.Placed(part, 0), new Scalar.Placed(part, 1), new Scalar.Placed(part, 2));

    [Description("Where a part stands on screen, in points from the top left of the viewport")]
    public static ScalarPoint OnScreen(WidgetPart part) => new(new Scalar.Projected(part, 0), new Scalar.Projected(part, 1), 0d);

    [Description("Where a share of the viewport lies on screen, in points from its top left. The last corner gives its size")]
    public static ScalarPoint OnScreen(UnitPoint at) => new(new Scalar.ViewportPoint(at, 0), new Scalar.ViewportPoint(at, 1), 0d);

    public ScalarPoint Offset(Plane axes, Scalar x, Scalar y) => Offset(axes, x, y, 0d);

    public ScalarPoint Offset(Plane axes, Scalar x, Scalar y, Scalar z)
        => new(
            X + axes.XAxis.X * x + axes.YAxis.X * y + axes.ZAxis.X * z,
            Y + axes.XAxis.Y * x + axes.YAxis.Y * y + axes.ZAxis.Y * z,
            Z + axes.XAxis.Z * x + axes.YAxis.Z * y + axes.ZAxis.Z * z);

    public ScalarPoint Around(Plane axes, Scalar radius, Scalar angle) => Offset(axes, radius.Cosine(angle), radius.Sine(angle));

    public ScalarPoint Toward(ScalarPoint to, Scalar at) => new(at.Choose(to.X, X), at.Choose(to.Y, Y), at.Choose(to.Z, Z));

    public Scalar Distance(ScalarPoint other) => ((other.X - X).Power(2d) + (other.Y - Y).Power(2d) + (other.Z - Z).Power(2d)).Power(0.5d);

    internal Point3d Value(ScalarScope scope) => new(X.Value(scope), Y.Value(scope), Z.Value(scope));
}

internal sealed record ScalarScope(Func<Bound, int, double> Component, Func<ScalarScope, WidgetPart, int, double> Placed,
    Func<WidgetPart, WidgetStyleState, bool> In, Func<KeyModifiers> Held, double PointSize) {
    private static readonly Seq<WidgetStyleState> s_precedence = [
        WidgetStyleState.Disabled, WidgetStyleState.Faulted, WidgetStyleState.Pressed, WidgetStyleState.Selected, WidgetStyleState.Hover,
    ];

    internal Func<Bound, int, double> InitialComponent { get => field ?? Component; init; }
    internal Func<Bound, int, double> RequestedComponent { get => field ?? Component; init; }
    internal Option<(double Value, ReadoutFormat Format)> Displacement { get; init; }
    internal Func<Key, Key, UnitPoint, Point2d> Control { get; init; } = static (_, _, _) => Point2d.Unset;
    internal Func<UnitPoint, Point2d> Viewport { get; init; } = static _ => Point2d.Unset;

    [Description("A place in the model under a point of the screen, halfway through what the camera sees. None stands without a viewport")]
    internal Func<Point2d, Point3d> Place { get; init; } = static _ => new Point3d(double.NaN, double.NaN, double.NaN);

    internal Func<WidgetPart, double> Proximity { get; init; } = static _ => double.MaxValue;
    internal Func<WidgetPart, Point3d, double> ProximityAt { get; init; } = static (_, _) => double.MaxValue;
    internal Func<WidgetPart, double> PointAt { get; init; } = static _ => 0d;
    internal Func<WidgetPart, int, double> Projected { get; init; } = static (_, _) => 0d;
    internal Func<WidgetPart, double> Seen { get; init; } = static _ => 1d;
    internal Func<WidgetPart, WidgetPart, double> Taken { get; init; } = static (_, _) => 0d;

    internal static ScalarScope Still { get; } = Resting(static (_, _) => false, static () => KeyModifiers.None, 1d);

    internal double Read(Scalar.Read read)
        => (read switch {
            { Kind: rhino_operation_kind.initial } => InitialComponent,
            { Kind: rhino_operation_kind.requested } => RequestedComponent,
            _ => Component,
        })(read.Of, read.Component);

    internal Option<WidgetStyleState> Resolved(WidgetPart part) => s_precedence.Find(state => In(part, state));

    internal static ScalarScope Resting(Func<WidgetPart, WidgetStyleState, bool> states, Func<KeyModifiers> held, double pointSize)
        => new(
            static (bound, index) => BoundComponents.For(bound).ToOption().Bind(codec => codec.Values.At(index)).IfNone(double.NaN),
            static (scope, part, axis) => part.Placed(scope).Map(moved => (moved * Point3d.Origin)[axis]).IfFail(double.NaN),
            states,
            held,
            pointSize);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Scalars {
    extension(Bound value) {
        public Scalar Number(int component = 0) => new Scalar.Read(value, component);

        public Scalar Initial(int component = 0) => new Scalar.Read(value, component) { Kind = rhino_operation_kind.initial };

        public Scalar Requested(int component = 0) => new Scalar.Read(value, component) { Kind = rhino_operation_kind.requested };

        internal Fin<Seq<ComponentRow>> Rows => BoundComponents.For(value).Map(static codec => codec.Rows);
    }

    extension<T>(Seq<T> items) {
        internal Option<T> Nearest(double at) => double.Round(at, MidpointRounding.ToEven) is >= 0d and var index && index < items.Count ? items[(int)index] : None;
    }

    extension<T>(Bound<T> value) where T : notnull {
        public Scalar Is(T item)
            => ComponentSchema<T>.Typed
                .Filter(codec => codec.Represents(value.Domain))
                .Map(codec => (codec.Width, Components: codec.Split(value.Domain, item)))
                .Filter(static split => split.Components.Count == split.Width)
                .Map(split => split.Components.Map((component, index) => value.Number(index).Is(component)).Fold((Scalar)1d, static (all, next) => all * next))
                .IfNone(0d);

        internal Bound<TPart> Part<TPart>(Key key, Func<T, TPart> read, Func<T, TPart, Fin<T>> write) where TPart : notnull
            => value.Focused(held => Some(read(held)), write) with { Key = key.Under(value.Key) };
    }

    extension<T>(Bound<T>) where T : notnull, System.Numerics.INumberBase<T> {
        public static Scalar operator -(Bound<T> value) => -value.Number();

        public static Scalar operator +(Bound<T> left, Bound<T> right) => left.Number() + right.Number();

        public static Scalar operator +(Bound<T> left, Scalar right) => left.Number() + right;

        public static Scalar operator +(Scalar left, Bound<T> right) => left + right.Number();

        public static Scalar operator -(Bound<T> left, Bound<T> right) => left.Number() - right.Number();

        public static Scalar operator -(Bound<T> left, Scalar right) => left.Number() - right;

        public static Scalar operator -(Scalar left, Bound<T> right) => left - right.Number();

        public static Scalar operator *(Bound<T> left, Bound<T> right) => left.Number() * right.Number();

        public static Scalar operator *(Bound<T> left, Scalar right) => left.Number() * right;

        public static Scalar operator *(Scalar left, Bound<T> right) => left * right.Number();

        public static Scalar operator /(Bound<T> left, Bound<T> right) => left.Number() / right.Number();

        public static Scalar operator /(Bound<T> left, Scalar right) => left.Number() / right;

        public static Scalar operator /(Scalar left, Bound<T> right) => left / right.Number();

        public static Scalar operator <(Bound<T> left, Bound<T> right) => left.Number() < right.Number();

        public static Scalar operator <(Bound<T> left, Scalar right) => left.Number() < right;

        public static Scalar operator <(Scalar left, Bound<T> right) => left < right.Number();

        public static Scalar operator >(Bound<T> left, Bound<T> right) => left.Number() > right.Number();

        public static Scalar operator >(Bound<T> left, Scalar right) => left.Number() > right;

        public static Scalar operator >(Scalar left, Bound<T> right) => left > right.Number();
    }
}
