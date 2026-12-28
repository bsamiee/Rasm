using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Solids;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CrossingShapes(params Seq<Curve> Values) : Shapes<Curve>(Values) {
    public Seq<Point3d> Points { get; init; }
}

public sealed record ShapeCrossing(GeometryBase Other) : IOperation<GeometryBase, CrossingShapes> {
    public bool Join { get; init; } = true;

    public IO<CrossingShapes> Run(Conditions conditions, GeometryBase subject)
        => Calls.OnGeometry([subject, Other],
            (from first in Lowered(subject)
             from second in Lowered(Other)
             from crossed in (first, second) switch {
                 (Brep brep, Brep other) => Crossed(() => (Intersection.BrepBrep(brep, other, conditions.Tolerances.Absolute, Join, out Curve[] curves, out Point3d[] points), (curves, points))),
                 (Brep brep, Surface surface) => Mixed(brep, surface, conditions.Tolerances.Absolute),
                 (Surface surface, Brep brep) => Mixed(brep, surface, conditions.Tolerances.Absolute),
                 (Surface surface, Surface other) => Crossed(() => (
                     Intersection.SurfaceSurface(surface, other, conditions.Tolerances.Absolute, out Curve[] curves, out Point3d[] points), (curves, points))),
                 (Brep or Surface, var unmatched) => IO.fail<CrossingShapes>(Fault.Of(RhinoReason.Mismatched, unmatched.ObjectType)),
                 (var unmatched, _) => IO.fail<CrossingShapes>(Fault.Of(RhinoReason.Mismatched, unmatched.ObjectType)),
             }
             select crossed).Bracket());

    private static IO<GeometryBase> Lowered(GeometryBase geometry)
        => geometry is BrepFace or Extrusion or SubD
            ? BrepConversion.Scoped(geometry).Map(static GeometryBase (brep) => brep)
            : IO.pure(geometry);

    private IO<CrossingShapes> Mixed(Brep brep, Surface surface, double tolerance)
        => Crossed(() => (Intersection.BrepSurface(brep, surface, tolerance, Join, out Curve[] curves, out Point3d[] points), (curves, points)));

    private static IO<CrossingShapes> Crossed(Func<(bool Accepted, (Curve[]? Curves, Point3d[]? Points) Out)> host)
        => (from answer in Scopes.Captured(host, static result => result.Out.Curves ?? [])
            from accepted in IO.lift(Fault.Unless(answer.Accepted, RhinoReason.Declined, nameof(ShapeCrossing)))
            from curves in Calls.Many(() => answer.Out.Curves, minimum: 0)
            select new CrossingShapes(curves) { Points = Conversions.Rows(answer.Out.Points) }).BracketFail();
}
