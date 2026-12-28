using Rasm.Editing.Values;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rhino;

namespace Rasm.RhinoCommon.Modeling.Placement;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union Law(double, (double Start, double End), Func<double, double>, Response<double>) {
    public double At(double t)
        => this switch {
            double value => value,
            ValueTuple<double, double>(var start, var end) => double.Lerp(start, end, t),
            Func<double, double> map => map(t),
            Response<double> response => response.At(t).IfNone(double.NaN),
            null => double.NaN,
        };

    public Fin<Seq<(double Parameter, double Value)>> Sampled(Tolerances tolerances, Curve curve, Spacing spacing, bool includeEnds = false, Option<CurveMeasure> measure = default) {
        Law law = this;
        return from parameters in spacing.On(tolerances, curve)
               let span = curve.Domain
               let positions = includeEnds ? span.T0.Cons(parameters.Filter(t => span.IncludesParameter(t, strict: true))).Add(span.T1).Strict() : parameters
               from coordinates in measure.IfNone(CurveMeasure.NormalizedLength).Coordinates(curve, positions)
               from samples in Calls.Each(positions.Zip(coordinates), (place, index) => Fault.Ensure(law.At(place.Second), RhinoMath.IsValidDouble, RhinoReason.Invalid, index)
                   .Map(value => (Parameter: place.First, Value: value)))
               select samples;
    }
}

public sealed record LawPlacement {
    public Law Twist { get; init; } = 0d;

    public Law Scale { get; init; } = 1d;

    public Law OffsetX { get; init; } = 0d;

    public Law OffsetY { get; init; } = 0d;

    public Transform At(Plane basis, Plane frame, double t) {
        double scale = Scale.At(t);
        return Transform.PlaneToPlane(basis, Alignment.Spun(frame, Twist.At(t)) with { Origin = frame.PointAt(OffsetX.At(t), OffsetY.At(t)) })
            * Transform.Scale(basis, scale, scale, 1d);
    }
}
