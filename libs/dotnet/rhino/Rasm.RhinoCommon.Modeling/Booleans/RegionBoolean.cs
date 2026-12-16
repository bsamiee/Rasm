using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Booleans;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record RegionShapes(params Seq<Curve> Values) : Shapes<Curve>(Values) {
    public Seq<(Seq<int> Boundary, Seq<int> Points)> Regions { get; init; }
}

[TypeShape(InferClosedTypePolymorphism = true)]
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
                        (from regions in United(conditions.Tolerances.Absolute, curves.Second)
                         from held in Products.Acquired(IO.pure(regions.Map(static region => region.Piece).Strict()))
                         from owned in IO.lift(Products.Each(regions, static (region, at) => Fault.Unless(!region.From.IsEmpty, RhinoReason.Missing, region.From, at)))
                         select held).BracketFail(),
                        (first, outer) => Products.Many(() => Curve.CreateBooleanIntersection(first, outer, conditions.Tolerances.Absolute), required: false)),
                    difference: curves.PerFirst(first => Products.Many(() => Curve.CreateBooleanDifference(first, curves.Second, conditions.Tolerances.Absolute), required: false)))
                .Map(static rows => new RegionShapes(rows.Map(static row => row.Piece).Strict()) { Sources = rows.Map(static row => row.From).Strict() }),
            Bounded { Plane: var plane, Around: var around, Merged: var merged } =>
                (from found in use(Products.Of(() => around.IsEmpty
                     ? Curve.CreateBooleanRegions(curves.All, plane, merged, conditions.Tolerances.Absolute)
                     : Curve.CreateBooleanRegions(curves.All, plane, around, merged, conditions.Tolerances.Absolute)))
                 from shapes in Products.Transfer(toSeq(Range(0, found.RegionCount)).Map(region => Products.Many(() => found.RegionCurves(region), required: false)).Strict())
                 let owners = toSeq(Range(0, found.PointCount)).Map(point => (Point: point, Region: found.RegionPointIndex(point))).Strict()
                 select new RegionShapes(shapes.Flatten().Strict()) {
                     Regions = shapes.Zip(shapes.Scan(0, static (start, boundaries) => start + boundaries.Count))
                         .Map((row, region) => (Boundary: toSeq(Range(row.Second, row.First.Count)).Strict(), Points: owners.Filter(owner => owner.Region == region).Map(static owner => owner.Point).Strict()))
                         .Strict(),
                     Sources = shapes.Map((boundaries, region) => boundaries.Map((_, boundary) => toSeq(Enumerable.Range(0, found.SegmentCount(region, boundary))
                             .Select(segment => found.SegmentDetails(region, boundary, segment, out Interval _, out bool _))
                             .Where(static curve => curve >= 0)
                             .Distinct()).Strict()))
                         .Flatten()
                         .Strict(),
                 }).Bracket(),
        });

    private static IO<Seq<(Curve Piece, Seq<int> From)>> United(double tolerance, Seq<Curve> curves)
        => from united in Products.Many(() => (Curve.CreateBooleanUnion(curves, tolerance, out int[] key), key), required: false)
           let owners = united.Out.Select(static (owner, input) => (Owner: owner, Input: input)).ToLookup(static entry => entry.Owner, static entry => entry.Input)
           select united.Values.Map((region, index) => (Piece: region, From: toSeq(owners[index]).Strict())).Strict();
}
