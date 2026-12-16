using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Booleans;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record RegionShapes(params Seq<Curve> Values) : Shapes<Curve>(Values) {
    public Seq<(Seq<int> Boundary, Seq<int> Points)> Regions { get; init; }
    public Seq<Seq<(int Curve, Interval Domain, bool Reversed)>> Segments { get; init; }
}

public closed record RegionBoolean : IOperation<Operands<Curve>, RegionShapes> {
    public sealed record Combined(SetOperation Operation) : RegionBoolean;

    public sealed record Bounded(Plane Plane) : RegionBoolean {
        public Seq<Point3d> Around { get; init; }

        public bool Merged { get; init; }
    }

    public IO<RegionShapes> Run(Conditions conditions, Operands<Curve> curves)
        => Products.OnGeometry(curves.Held, this switch {
            Combined { Operation: var operation } => operation.Combined(
                union: United(conditions.Tolerances.Absolute, curves.All),
                intersection: curves.Meet(
                    (from regions in Products.Acquired(United(conditions.Tolerances.Absolute, curves.Second))
                     from owned in IO.lift(Products.Each(regions.Sources, static (sources, at) => Fault.Unless(!sources.IsEmpty, RhinoReason.Missing, sources, at)))
                     select regions.Values).BracketFail(),
                    (first, outer) => Products.Many(() => Curve.CreateBooleanIntersection(first, outer, conditions.Tolerances.Absolute), minimum: 0)),
                difference: curves.PerFirst(first => Products.Many(() => Curve.CreateBooleanDifference(first, curves.Second, conditions.Tolerances.Absolute), minimum: 0)))
                .Map(static result => new RegionShapes(result.Values) { Sources = result.Sources }),
            Bounded { Plane: var plane, Around: var around, Merged: var merged } =>
                (from found in use(Products.Of(() => around.IsEmpty
                     ? Curve.CreateBooleanRegions(curves.All, plane, merged, conditions.Tolerances.Absolute)
                     : Curve.CreateBooleanRegions(curves.All, plane, around, merged, conditions.Tolerances.Absolute)))
                 let regions = toSeq(Range(0, found.RegionCount))
                 let owners = Enumerable.Range(0, found.PointCount).ToLookup(found.RegionPointIndex)
                 from segments in IO.lift(Products.Each(regions.Bind(region =>
                     toSeq(Range(0, found.BoundaryCount(region))).Map(boundary => (Region: region, Boundary: boundary))), (row, _) =>
                     Products.Each(toSeq(Range(0, found.SegmentCount(row.Region, row.Boundary))), (segment, index) =>
                         Conversions.Required(Conversions.Present(found.SegmentDetails(row.Region, row.Boundary, segment, out Interval domain, out bool reversed)), index, row)
                             .Map(curve => (Curve: curve, Domain: domain, Reversed: reversed)))))
                 from shapes in Products.Transfer(regions.Map(region => Products.Many(() => found.RegionCurves(region), minimum: 0)))
                 select new RegionShapes(shapes.Flatten().Strict()) {
                     Regions = shapes.Zip(shapes.Scan(0, static (start, boundaries) => start + boundaries.Count))
                         .Map((row, region) => (Boundary: toSeq(Range(row.Second, row.First.Count)).Strict(), Points: toSeq(owners[region]).Strict())).Strict(),
                     Segments = segments,
                     Sources = segments.Map(static boundary => boundary.Map(static segment => segment.Curve).Distinct().Strict()).Strict(),
                 }).Bracket(),
        });

    private static IO<Shapes<Curve>> United(double tolerance, Seq<Curve> curves)
        => from united in Products.Many(() => (Curve.CreateBooleanUnion(curves, tolerance, out int[] key), key), minimum: 0)
           let owners = united.Out.Select(static (owner, input) => (Owner: owner, Input: input)).ToLookup(static entry => entry.Owner, static entry => entry.Input)
           select new Shapes<Curve>(united.Values) { Sources = united.Values.Map((_, index) => toSeq(owners[index]).Strict()).Strict() };
}
