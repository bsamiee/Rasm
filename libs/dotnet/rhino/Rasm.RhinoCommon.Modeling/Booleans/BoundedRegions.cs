using System.Collections.Generic;
using Rasm.RhinoCommon.Units;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Modeling.Booleans;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record RegionShapes : Shapes<Curve> {
    private readonly CurveBooleanRegions _projections;

    internal RegionShapes(Seq<Curve> values, CurveBooleanRegions projections, PlanarFigure planar) : base(values) => (_projections, Planar) = (projections, planar);

    public PlanarFigure Planar { get; }
    public Seq<(Seq<int> Boundary, Seq<int> Points)> Regions { get; init; }
    public Seq<Seq<(int Curve, Interval Domain, bool Reversed)>> Segments { get; init; }

    protected override IEnumerable<IDisposable> Owned => base.Owned.Append(_projections);

    public IO<Curve> Segment(int boundary, int index)
        => (from held in IO.lift(Conversions.Within(boundary, Segments.Count).Bind(_ => Conversions.Within(index, Segments[boundary].Count)))
            let row = Segments[boundary][index]
            from projected in Scopes.Acquired(Calls.Of(() => _projections.PlanarCurve(row.Curve)))
            from segment in Scopes.Transfer(Calls.Of(() => projected.Trim(row.Domain)), piece => Calls.Accepted(() => (!row.Reversed || piece.Reverse(), piece)))
            select segment).Bracket();
}

public sealed record BoundedRegions(Plane Plane) : IOperation<Seq<Curve>, RegionShapes> {
    public Seq<Point3d> Around { get; init; }

    public bool Merged { get; init; }

    public IO<RegionShapes> Run(Conditions conditions, Seq<Curve> curves) => Attempt(conditions, curves).Bind(static made => made.Whole);

    public IO<RegionShapes> Attempt(Conditions conditions, Seq<Curve> curves)
        => Calls.OnGeometry([.. curves], Scopes.Transfer(Calls.Of(() => Around.IsEmpty
                ? Curve.CreateBooleanRegions(curves, Plane, Merged, conditions.Tolerances.Absolute)
                : Curve.CreateBooleanRegions(curves, Plane, Around, Merged, conditions.Tolerances.Absolute)), Read)
            .Map(made => made with { Findings = made.Unused(curves.Count) }));

    private IO<RegionShapes> Read(CurveBooleanRegions found) {
        Seq<int> regions = toSeq(Range(0, found.RegionCount));
        ILookup<int, int> owners = Enumerable.Range(0, found.PointCount).ToLookup(found.RegionPointIndex);
        return (from segments in IO.lift(Calls.Each(regions.Bind(region =>
                    toSeq(Range(0, found.BoundaryCount(region))).Map(boundary => (Region: region, Boundary: boundary))), (row, _) =>
                    Calls.Each(toSeq(Range(0, found.SegmentCount(row.Region, row.Boundary))), (segment, index) =>
                        Conversions.Required(Conversions.Present(found.SegmentDetails(row.Region, row.Boundary, segment, out Interval domain, out bool reversed)), index, row)
                            .Map(curve => (Curve: curve, Domain: domain, Reversed: reversed)))))
                from shapes in Scopes.Captured(Scopes.Transfer(regions.Map(region => Calls.Many(() => found.RegionCurves(region)))), static rows => rows.Flatten().AsEnumerable())
                from outlines in IO.lift(Calls.Each(shapes, (boundaries, region) =>
                    Fault.Unless(boundaries.Count == found.BoundaryCount(region), RhinoReason.Mismatched, boundaries.Count, region)
                        .Bind(_ => PlanarRegion.Validated(boundaries[0], boundaries.Tail))))
                select new RegionShapes(shapes.Flatten().Strict(), found, new PlanarFigure(Plane) { Regions = outlines }) {
                    Regions = shapes.Zip(shapes.Scan(0, static (start, boundaries) => start + boundaries.Count))
                        .Map((row, region) => (Boundary: toSeq(Range(row.Second, row.First.Count)).Strict(), Points: toSeq(owners[region]).Strict())).Strict(),
                    Segments = segments,
                    Sources = segments.Map(static boundary => boundary.Map(static segment => segment.Curve).Distinct().Strict()).Strict(),
                }).BracketFail();
    }
}
