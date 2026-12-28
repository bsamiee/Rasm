using MathNet.Numerics;
using MathNet.Numerics.RootFinding;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record CatenaryShape {
    public sealed record Through(Point3d Point) : CatenaryShape;

    public sealed record Length(double Value) : CatenaryShape {
        internal double Scale(double chord, double span) {
            double slack = double.Sqrt((Value - chord) / span) * double.Sqrt((Value + chord) / span);
            double ratio = double.Hypot(1d, slack);
            double lower = double.Asinh(slack);
            double halfWidth = Brent.FindRoot(t => double.Sinh(t) / t - ratio, lower, 2d * lower, Precision.DoublePrecision);
            return span / (2d * halfWidth);
        }
    }

    public sealed record Parameter(double Value) : CatenaryShape;

    public sealed record Apex(Point3d Point) : CatenaryShape;
}

public sealed record Catenary(Vector3d Axis, CatenaryShape Shape) : IOperation<(Point3d Start, Point3d End), Shapes<Curve>> {
    public bool Smooth { get; init; } = true;

    public int Points { get; init; } = 20;

    public IO<Shapes<Curve>> Run(Conditions conditions, (Point3d Start, Point3d End) subject)
        => from chord in IO.lift(() => subject.Start.DistanceTo(subject.End) switch {
            > 0d and < double.PositiveInfinity and var span => Fin.Succ(span),
            var span => Fault.Of(RhinoReason.OutOfRange, span),
        })
           let span = Vector3d.CrossProduct(subject.End - subject.Start, Axis).Length / Axis.Length
           from valid in IO.lift(Fault.Unless(Shape is not CatenaryShape.Length arc
               || (arc.Value > chord && double.IsFinite(arc.Value) && span is > 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, Shape))
           let normalized = Transform.Scale(subject.Start, 1d / chord)
           let restored = Transform.Scale(subject.Start, chord)
           from made in Monad.recur<IO, (int Points, double Prior), (Curve Value, (Point3d Apex, double Parameter, double Length, double Deviation) Out)>(
               (Points, double.PositiveInfinity), sampled => Calls.Of(() => {
                   Point3d apex;
                   double parameter;
                   double length;
                   double deviation;
                   Point3d near = normalized * subject.End;
                   Curve curve = Shape switch {
                       CatenaryShape.Through through => Curve.CreateCatenaryCurveThroughPoint(subject.Start, near, Axis, normalized * through.Point,
                           Smooth, sampled.Points, out apex, out parameter, out length, out deviation),
                       CatenaryShape.Length arc => Curve.CreateCatenaryCurveFromParameter(subject.Start, near, Axis, arc.Scale(chord, span) / chord,
                           Smooth, sampled.Points, out apex, out parameter, out length, out deviation),
                       CatenaryShape.Parameter shape => Curve.CreateCatenaryCurveFromParameter(subject.Start, near, Axis, shape.Value / chord,
                           Smooth, sampled.Points, out apex, out parameter, out length, out deviation),
                       CatenaryShape.Apex top => Curve.CreateCatenaryCurveFromApex(subject.Start, near, Axis, normalized * top.Point,
                           Smooth, sampled.Points, out apex, out parameter, out length, out deviation),
                   };
                   return (curve, (Apex: apex, Parameter: parameter, Length: length, Deviation: deviation));
               }).Bind(fit => chord * fit.Out.Deviation > conditions.Tolerances.Absolute && fit.Out.Deviation < sampled.Prior
                   ? IO.lift(fit.Value.Dispose).Map(_ => Next.Loop<(int Points, double Prior), (Curve Value, (Point3d Apex, double Parameter, double Length, double Deviation) Out)>(
                       (2 * sampled.Points, fit.Out.Deviation)))
                   : IO.pure(Next.Done<(int Points, double Prior), (Curve Value, (Point3d Apex, double Parameter, double Length, double Deviation) Out)>(fit)))).As()
           from curve in Scopes.Transfer(IO.pure(made.Value), curve => Calls.Accepted(() => curve.Transform(restored)).Map(_ => curve))
           select new Shapes<Curve>(curve) {
               Findings = [new Finding.Catenary(restored * made.Out.Apex, chord * made.Out.Parameter, chord * made.Out.Length),
                   new Finding.Deviation(chord * made.Out.Deviation)],
           };
}
