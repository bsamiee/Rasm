using System.Diagnostics.CodeAnalysis;
using MathNet.Numerics.Interpolation;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rhino;

namespace Rasm.RhinoCommon.Modeling.Placement;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Law {
    public sealed record Constant(double Value) : Law;

    public sealed record Linear(double Start, double End) : Law;

    public sealed record Function(Func<double, double> Map) : Law;

    public sealed record Through : Law {
        public Seq<(double At, double Value)> Keys { get; }

        internal IInterpolation Spline { get; }

        private Through(Seq<(double At, double Value)> keys, IInterpolation spline) => (Keys, Spline) = (keys, spline);

        [MethodShape]
        public static Fin<Through> Validated(Seq<(double At, double Value)> keys)
            => from valid in Calls.Each(keys, static (key, index) =>
                   Fault.Ensure(key, static point => RhinoMath.IsValidDouble(point.At) && RhinoMath.IsValidDouble(point.Value), RhinoReason.OutOfRange, index))
               let sorted = toSeq(valid.Distinct().OrderBy(static key => key.At)).Strict()
               from paired in Fault.Unless(sorted.Count >= 2 && sorted.Zip(sorted.Tail).ForAll(static pair => pair.First.At < pair.Second.At), RhinoReason.OutOfRange, keys)
               let x = sorted.Select(static key => key.At).ToArray()
               let y = sorted.Select(static key => key.Value).ToArray()
               select new Through(sorted, sorted.Count is 2 ? LinearSpline.InterpolateSorted(x, y) : CubicSpline.InterpolatePchipSorted(x, y));

        public bool Equals([NotNullWhen(true)] Through? other) => other is not null && Keys.Equals(other.Keys);

        public override int GetHashCode() => Keys.GetHashCode();
    }

    public double At(double t)
        => this switch {
            Constant { Value: var value } => value,
            Linear { Start: var start, End: var end } => double.Lerp(start, end, t),
            Function { Map: var map } => map(t),
            Through { Spline: var spline } => spline.Interpolate(t),
        };

    public Fin<Seq<(double Parameter, double Value)>> Sampled(Tolerances tolerances, Curve curve, Spacing spacing, bool includeEnds = false, Option<CurveMeasure> measure = default)
        => from parameters in spacing.On(tolerances, curve)
           let span = curve.Domain
           let positions = includeEnds ? span.T0.Cons(parameters.Filter(t => span.IncludesParameter(t, strict: true))).Add(span.T1) : parameters
           from stations in measure.IfNone(CurveMeasure.NormalizedLength).Read(curve, span, positions)
           from samples in Calls.Each(stations, (station, index) => Fault.Ensure(At(station.Coordinate), RhinoMath.IsValidDouble, RhinoReason.Invalid, index)
               .Map(value => (station.Parameter, Value: value)))
           select samples;

    public static Fin<Through> Even(Seq<double> values)
        => Fault.Unless(values.Count > 1, RhinoReason.OutOfRange, values.Count)
            .Bind(_ => Through.Validated(values.Map((value, index) => (At: index / (values.Count - 1d), Value: value))));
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
}
