using System.ComponentModel;
using Rasm.Geometry;
using Rasm.Geometry.Curves;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Modeling.Solids;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Solid an outline of straight and circular sides makes between two distances along the normal of its frame, with one face for the sides that go on smoothly")]
public sealed record OutlineSolid(Plane Frame, Interval Through) : ISingleOperation<ArcPolygon, Brep> {
    [Description("Length of one unit of the outline")]
    public double Scale { get; init; } = 1d;

    [Description("The outline at either end, where the ends differ. It keeps every ring with the number and the order of its sides, and each side runs straight from one end to the other")]
    public Option<Func<ArcPolygon, double, ArcPolygon>> Drafted { get; init; }

    public IO<Brep> Run(Conditions conditions, ArcPolygon outline)
        => IO.lift(() => Fault.Unless(double.Abs(Through.Length) > conditions.Tolerances.Absolute, RhinoReason.OutOfRange, Through))
            >> Drafted.Match(
                Some: drafted => Tapered(conditions, outline, drafted),
                None: () => Straight(conditions, outline));

    private IO<Brep> Straight(Conditions conditions, ArcPolygon outline)
        => (from rings in Scopes.Acquired(Scopes.Transfer(Drawn(conditions, outline, Seams(conditions, outline), Through.T0)))
            from extruded in Scopes.Acquired(new ProfileExtrusion(At(Through.T0), Through.Length) { Nested = true }.Single(conditions, rings))
            from solid in Parted(conditions, extruded)
            select solid).Bracket();

    private IO<Brep> Tapered(Conditions conditions, ArcPolygon outline, Func<ArcPolygon, double, ArcPolygon> drafted)
        => (from ends in IO.lift(() => (First: drafted(outline, Through.T0), Last: drafted(outline, Through.T1)))
            from paired in IO.lift(() => Fault.Unless(Sides(ends.First) == Sides(outline) && Sides(ends.Last) == Sides(outline),
                RhinoReason.Mismatched, (Sides(outline), Sides(ends.First), Sides(ends.Last))))
            let seams = Seams(conditions, ends.First)
            from near in Scopes.Acquired(Scopes.Transfer(Drawn(conditions, ends.First, seams, Through.T0)))
            from far in Scopes.Acquired(Scopes.Transfer(Drawn(conditions, ends.Last, seams, Through.T1)))
            from walls in Scopes.Acquired(Scopes.Transfer(near.Zip(far, (start, end) =>
                Scopes.Acquired(Calls.Of(() => NurbsSurface.CreateRuledSurface(start, end))).Bind(surface => Parted(conditions, surface)).Bracket())))
            from caps in Scopes.Acquired(Scopes.Transfer(Seq(near, far).Map(rings =>
                Calls.Many(() => Brep.CreatePlanarBreps(rings, conditions.Tolerances.Absolute)).Bind(static made => new Shapes<Brep>(made).Only))))
            from solid in BrepCombination.Joined.With(conditions, (walls + caps).Strict(), made =>
                IO.lift(() => made.Values is [{ IsSolid: true }]
                    ? Fin.Succ(unit)
                    : Fault.Of(RhinoReason.Declined, Diagnosis.Located(conditions.Tolerances.Absolute, made.Values, DefectKind.NakedEdges)))
                >> Scopes.Transfer(made.Only, BrepEdit.Outward))
            select solid).Bracket();

    private static IO<Brep> Parted(Conditions conditions, GeometryBase shape)
        => Scopes.Acquired(new BrepConversion().Run(conditions, shape)).Bind(whole => new BrepEdit.SplitKinks().Run(conditions, whole)).Bracket();

    private static Seq<int> Sides(ArcPolygon outline) => outline.Rings.Map(static ring => ring.Count).Strict();

    private static Seq<int> Seams(Conditions conditions, ArcPolygon outline) {
        double smooth = conditions.Tolerances.Angle;
        return outline.Rings.Map(ring => ring.Map((side, at) => (Before: ring[(at + ring.Count - 1) % ring.Count], After: side, At: at))
            .Find(corner => double.Abs((corner.After.Arc.Match(Some: static arc => arc.Tangent(0d), None: () => corner.After.To - corner.After.From)
                / corner.Before.Arc.Match(Some: static arc => arc.Tangent(1d), None: () => corner.Before.To - corner.Before.From)).Phase) > smooth)
            .Map(static corner => corner.At).IfNone(0)).Strict();
    }

    private Plane At(double distance) => Frame with { Origin = Frame.Origin + distance * Frame.ZAxis };

    private Seq<IO<Curve>> Drawn(Conditions conditions, ArcPolygon outline, Seq<int> seams, double distance) {
        Transform place = Transform.PlaneToPlane(Plane.WorldXY, At(distance)) * Transform.Scale(Point3d.Origin, Scale);
        double least = conditions.Tolerances.Absolute / 100d;
        return outline.Rings.Zip(seams, (ring, seam) => Scopes.Transfer(CurveCombination.Appended((ring.Skip(seam) + ring.Take(seam)).Map(side => Calls.Of<Curve>(() => {
            (Point3d from, Point3d to) = (side.From.Raised.ToPoint3d(), side.To.Raised.ToPoint3d());
            return side.Arc.Filter(arc => arc.Length * double.Abs(arc.Sweep) * Scale / 8d > least).Match<Curve>(
                Some: arc => new ArcCurve(new Arc(from, arc.Tangent(0d).Raised.ToDirection(), to), 0d, 1d),
                None: () => new LineCurve(new Line(from, to), 0d, 1d));
        }))), curve => Calls.Accepted(() => curve.Transform(place)).Map(_ => curve)));
    }
}
