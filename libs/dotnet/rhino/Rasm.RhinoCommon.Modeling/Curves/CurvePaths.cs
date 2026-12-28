using Rasm.Geometry.Paths;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Placement;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class CurvePaths {
    extension(Curve curve) {
        public IO<VectorSubpath> Subpath(Tolerances tolerances, Plane frame)
            => Calls.OnGeometry([curve], (
                from valid in IO.lift(Fault.Unless(frame.IsValid, RhinoReason.Invalid, frame))
                from flat in Scopes.Acquired(Calls.Of(() => Curve.ProjectToPlane(curve, frame)))
                from pieces in Scopes.Acquired(Calls.Many(() => flat.DuplicateSegments(), minimum: 0))
                from drawn in Calls.Each((pieces.IsEmpty ? Seq(flat) : pieces).Map(piece => Drawn(tolerances, piece, frame)))
                let start = flat.PointAtStart.ToComplex(frame)
                let segments = drawn.Flatten().Strict()
                select flat.IsClosed
                    ? new VectorSubpath(start, segments.Init.Add(segments[^1] with { End = start }).Strict(), Closed: true)
                    : new VectorSubpath(start, segments)).Bracket());
    }

    private static IO<Seq<VectorSegment>> Drawn(Tolerances tolerances, Curve piece, Plane frame) {
        return IO.lift(() => piece.IsLinear(tolerances.Absolute) ? Some(Seq<VectorSegment>(new VectorSegment.Line(At(1d))))
                : piece.TryGetArc(frame, out Arc arc, tolerances.Absolute) ? Some(piece.IsClosed ? Seq(Turned(arc, 0d, 0.5d), Turned(arc, 0.5d, 1d)) : Seq(Turned(arc, 0d, 1d)))
                : None)
            .Bind(exact => exact.Match(static held => IO.pure(held), () => Scopes.Acquired(Calls.Many(() => BezierCurve.CreateCubicBeziers(piece, tolerances.Absolute, tolerances.Angle)))
                .Map(beziers => beziers.Map<VectorSegment>(bezier => new VectorSegment.Cubic(
                    bezier.GetControlVertex3d(1).ToComplex(frame), bezier.GetControlVertex3d(2).ToComplex(frame), bezier.GetControlVertex3d(3).ToComplex(frame))).Strict())
                .Bracket()));

        System.Numerics.Complex At(double share) => piece.PointAt(piece.Domain.ParameterAt(share)).ToComplex(frame);

        VectorSegment Turned(Arc arc, double from, double to) {
            (System.Numerics.Complex start, System.Numerics.Complex middle, System.Numerics.Complex end) = (At(from), At((from + to) / 2d), At(to));
            System.Numerics.Complex center = arc.Center.ToComplex(frame);
            bool sweep = (System.Numerics.Complex.Conjugate(middle - start) * (end - middle)).Imaginary > 0d;
            bool large = ((end - center) / (start - center)).Phase < 0d == sweep;
            return new VectorSegment.Arc(arc.Radius, arc.Radius, 0d, large, sweep, end);
        }
    }
}
