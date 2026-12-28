using System.ComponentModel;
using Rasm.Geometry.Paths;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class CurvePaths {
    extension(Curve curve) {
        [Description("The curve seen along the normal of the frame, in its axes, with lines and circular arcs kept and cubics within tolerance elsewhere")]
        public IO<VectorSubpath> Subpath(Plane frame, Tolerances tolerances)
            => Calls.OnGeometry([curve], (
                from flat in Scopes.Acquired(Calls.Of(() => Curve.ProjectToPlane(curve, frame)))
                from pieces in Scopes.Acquired(Calls.Many(() => flat.DuplicateSegments(), minimum: 0))
                from drawn in Calls.Each((pieces.IsEmpty ? Seq(flat) : pieces).Map(piece => Drawn(piece, frame, tolerances)))
                let start = Planar(frame, flat.PointAtStart)
                let segments = drawn.Flatten().Strict()
                select flat.IsClosed
                    ? new VectorSubpath(start, segments.Init.Add(segments[^1] with { End = start }).Strict(), Closed: true)
                    : new VectorSubpath(start, segments)).Bracket());
    }

    private static IO<Seq<VectorSegment>> Drawn(Curve piece, Plane frame, Tolerances tolerances) {
        return IO.lift(() => piece.IsLinear(tolerances.Absolute) ? Some(Seq<VectorSegment>(new VectorSegment.Line(At(1d))))
                : piece.TryGetArc(frame, out Arc arc, tolerances.Absolute) ? Some(piece.IsClosed ? Seq(Turned(arc, 0d, 0.5d), Turned(arc, 0.5d, 1d)) : Seq(Turned(arc, 0d, 1d)))
                : None)
            .Bind(exact => exact.Match(static held => IO.pure(held), () => Scopes.Acquired(Calls.Many(() => BezierCurve.CreateCubicBeziers(piece, tolerances.Absolute, tolerances.Angle)))
                .Map(beziers => beziers.Map<VectorSegment>(bezier => new VectorSegment.Cubic(
                    Planar(frame, bezier.GetControlVertex3d(1)), Planar(frame, bezier.GetControlVertex3d(2)), Planar(frame, bezier.GetControlVertex3d(3)))).Strict())
                .Bracket()));

        System.Numerics.Complex At(double share) => Planar(frame, piece.PointAt(piece.Domain.ParameterAt(share)));

        VectorSegment Turned(Arc arc, double from, double to) {
            (System.Numerics.Complex start, System.Numerics.Complex middle, System.Numerics.Complex end) = (At(from), At((from + to) / 2d), At(to));
            System.Numerics.Complex center = Planar(frame, arc.Center);
            bool sweep = (System.Numerics.Complex.Conjugate(middle - start) * (end - middle)).Imaginary > 0d;
            bool large = ((end - center) / (start - center)).Phase < 0d == sweep;
            return new VectorSegment.Arc(arc.Radius, arc.Radius, 0d, large, sweep, end);
        }
    }

    private static System.Numerics.Complex Planar(Plane frame, Point3d point) => new((point - frame.Origin) * frame.XAxis, (point - frame.Origin) * frame.YAxis);
}
