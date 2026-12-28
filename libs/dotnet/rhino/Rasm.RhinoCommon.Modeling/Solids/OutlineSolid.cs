using System.ComponentModel;
using Rasm.Geometry;
using Rasm.Geometry.Curves;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Modeling.Solids;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Solid an outline of straight and circular sides makes between two distances along the normal of its frame, with one face for the sides that go on smoothly")]
public sealed record OutlineSolid(Plane Frame, Interval Through) : ISingleOperation<ArcPolygon, Brep> {
    [Description("Length of one unit of the outline")]
    public double Scale { get; init; } = 1d;

    [Description("The outline at a distance, where it changes with depth. It keeps the number and the order of its sides")]
    public Option<Func<ArcPolygon, double, ArcPolygon>> Drafted { get; init; }

    public IO<Brep> Run(Conditions conditions, ArcPolygon outline)
        => IO.lift(() => Fault.Unless(double.Abs(Through.Length) > conditions.Tolerances.Absolute, RhinoReason.OutOfRange, Through))
            >> Drafted.Match(
                Some: drafted => Tapered(conditions, drafted(outline, Through.T0), drafted(outline, Through.T1)),
                None: () => Straight(conditions, outline));

    private IO<Brep> Straight(Conditions conditions, ArcPolygon outline)
        => (from rings in Scopes.Acquired(Scopes.Transfer(Drawn(conditions, outline, Through.T0)))
            from extruded in Scopes.Acquired(new ProfileExtrusion(At(Through.T0), Through.Length) { Nested = true }.Single(conditions, rings))
            from solid in new BrepConversion { SplitKinkyFaces = true }.Run(conditions, extruded)
            select solid).Bracket();

    private IO<Brep> Tapered(Conditions conditions, ArcPolygon first, ArcPolygon last)
        => (from paired in IO.lift(() => Fault.Unless(Sides(first) == Sides(last), RhinoReason.Mismatched, (Sides(first), Sides(last))))
            from near in Scopes.Acquired(Scopes.Transfer(Drawn(conditions, first, Through.T0)))
            from far in Scopes.Acquired(Scopes.Transfer(Drawn(conditions, last, Through.T1)))
            from walls in Scopes.Acquired(Scopes.Transfer(near.Zip(far, (start, end) => (
                from surface in Scopes.Acquired(Calls.Of(() => NurbsSurface.CreateRuledSurface(start, end)))
                from whole in Scopes.Acquired(Calls.Of(() => Brep.CreateFromSurface(surface)))
                from parted in new BrepEdit.SplitKinks().Run(conditions, whole)
                select parted).Bracket())))
            from caps in Scopes.Acquired(Scopes.Transfer(Seq(near, far).Map(rings =>
                Calls.Many(() => Brep.CreatePlanarBreps(rings, conditions.Tolerances.Absolute)).Bind(static made => new Shapes<Brep>(made).Only))))
            from solid in Scopes.Transfer(BrepCombination.Joined.Single(conditions, (walls + caps).Strict()), static made =>
                IO.lift(() => Fault.Unless(made.IsSolid, RhinoReason.Declined, nameof(Brep.IsSolid))) >> BrepEdit.Outward(made))
            select solid).Bracket();

    private static Seq<int> Sides(ArcPolygon outline) => outline.Rings.Map(static ring => ring.Count);

    private Plane At(double distance) => Frame with { Origin = Frame.Origin + distance * Frame.ZAxis };

    private Seq<IO<Curve>> Drawn(Conditions conditions, ArcPolygon outline, double distance) {
        Transform place = Transform.PlaneToPlane(Plane.WorldXY, At(distance)) * Transform.Scale(Point3d.Origin, Scale);
        double least = conditions.Tolerances.Absolute / 100d;
        return outline.Rings.Map(ring => Scopes.Transfer(CurveCombination.Appended(ring.Map(side => Calls.Of<Curve>(() => {
            (Point3d from, Point3d to) = (side.From.Raised.ToPoint3d(), side.To.Raised.ToPoint3d());
            return side.Arc.Filter(arc => arc.Length * double.Abs(arc.Sweep) * Scale / 8d > least).Match<Curve>(
                Some: arc => new ArcCurve(new Arc(from, arc.Tangent(0d).Raised.ToDirection(), to), 0d, 1d),
                None: () => new LineCurve(new Line(from, to), 0d, 1d));
        }))), curve => Calls.Accepted(() => curve.Transform(place)).Map(_ => curve)));
    }
}
