using MathNet.Numerics.Interpolation;
using Rasm.RhinoCommon.Documents;

namespace Rasm.RhinoCommon.Modeling.Placement;

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record Law {
    public sealed record Constant(double Value) : Law;

    public sealed record Linear(double Start, double End) : Law;

    public sealed record Function(Func<double, double> Map) : Law;

    public sealed record Through : Law {
        private Through(Seq<(double At, double Value)> keys, IInterpolation spline) => (Keys, Spline) = (keys, spline);

        public Seq<(double At, double Value)> Keys { get; }

        internal IInterpolation Spline { get; }

        [MethodShape]
        public static Fin<Through> Validated(Seq<(double At, double Value)> keys)
            => from finite in Fault.Unless(keys.ForAll(static key => double.IsFinite(key.At) && double.IsFinite(key.Value)), RhinoReason.OutOfRange, keys.Count)
               let sorted = toSeq(keys.DistinctBy(static key => key.At).OrderBy(static key => key.At))
               from paired in Fault.Unless(sorted.Count >= 2, RhinoReason.OutOfRange, sorted.Count)
               let x = sorted.Map(static key => key.At).ToArray()
               let y = sorted.Map(static key => key.Value).ToArray()
               select new Through(sorted, sorted.Count is 2 ? LinearSpline.InterpolateSorted(x, y) : CubicSpline.InterpolatePchipSorted(x, y));

        public bool Equals([System.Diagnostics.CodeAnalysis.NotNullWhen(true)] Through? other) => other is not null && Keys.Equals(other.Keys);

        public override int GetHashCode() => Keys.GetHashCode();
    }

    public double At(double t)
        => this switch {
            Constant { Value: var value } => value,
            Linear { Start: var start, End: var end } => double.Lerp(start, end, t),
            Function { Map: var map } => map(t),
            Through { Spline: var spline } => spline.Interpolate(t),
        };

    public static Fin<Through> Even(Seq<double> values) => Through.Validated(values.Map((value, index) => (At: index / (values.Count - 1d), Value: value)));

    internal Spacing Sampled(Spacing fallback)
        => this switch {
            Through { Keys: var keys } => new Spacing.Lengths(keys.Map(static key => key.At)),
            Constant or Linear or Function => fallback,
        };
}

public sealed record LawPlacement {
    public Law Twist { get; init; } = new Law.Constant(0d);

    public Law Scale { get; init; } = new Law.Constant(1d);

    public Law OffsetX { get; init; } = new Law.Constant(0d);

    public Law OffsetY { get; init; } = new Law.Constant(0d);

    public Transform At(Plane basis, Plane frame, double t) {
        double scale = Scale.At(t);
        return Transform.PlaneToPlane(basis, Alignment.Spun(frame, Twist.At(t)) with { Origin = frame.PointAt(OffsetX.At(t), OffsetY.At(t)) })
            * Transform.Scale(basis, scale, scale, 1d);
    }

    internal Point3d At(Plane basis, Plane frame, double t, Point3d point) => At(basis, frame, t) * point;
}
