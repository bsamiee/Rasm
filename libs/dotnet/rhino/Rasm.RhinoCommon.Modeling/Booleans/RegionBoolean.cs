using System.Collections.Generic;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Modeling.Booleans;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record RegionShapes(params Seq<Curve> Values) : Shapes<Curve>(Values) {
    public Seq<(Seq<int> Boundary, Seq<int> Points)> Regions { get; init; }
    public Seq<Seq<(int Curve, Interval Domain, bool Reversed)>> Segments { get; init; }
    public Option<PlanarFigure> Planar { get; init; }
    internal Option<CurveBooleanRegions> Projections { get; init; }

    protected override IEnumerable<IDisposable> Owned => base.Owned.Concat(Projections.ToSeq());

    public IO<Curve> Segment(int boundary, int index)
        => (from source in IO.lift(Conversions.Required(Projections, subject: nameof(Segments)))
            from held in IO.lift(Conversions.Within(boundary, Segments.Count).Bind(_ => Conversions.Within(index, Segments[boundary].Count)))
            let row = Segments[boundary][index]
            from projected in Scopes.Acquired(Calls.Of(() => source.PlanarCurve(row.Curve)))
            from segment in Scopes.Transfer(Calls.Of(() => projected.Trim(row.Domain)), piece => Calls.Accepted(() => (!row.Reversed || piece.Reverse(), piece)))
            select segment).Bracket();
}

public closed record RegionBoolean : IOperation<Operands<Curve>, RegionShapes> {
    public sealed record Combined(SetOperation Operation) : RegionBoolean {
        internal IO<RegionShapes> Combine(double tolerance, Operands<Curve> curves) {
            IO<Shapes<Curve>> union = Shapes<Curve>.Mapped(curves.All.Count, () => (Curve.CreateBooleanUnion(curves.All, tolerance, out int[] key), key));
            IO<Shapes<Curve>> intersection = PerFirst(first => Scopes.Transfer(curves.Others.Map(second =>
                    Calls.Many(() => Curve.CreateBooleanIntersection(first, second, tolerance), minimum: 0)))
                .Map(static parts => parts.Filter(static rows => !rows.IsEmpty).Strict())
                .Using(
                    parts => parts.Count > 1 ? Calls.Many(() => Curve.CreateBooleanUnion(parts.Flatten(), tolerance)) : IO.pure(parts.Flatten().Strict()),
                    static (parts, outcome) => when(parts.Count > 1 || outcome.IsFail, IO.lift(() => Calls.Disposed(parts.Flatten()))).As()));
            IO<Shapes<Curve>> difference = PerFirst(first => curves.Others.IsEmpty
                ? Calls.Copied(first).Map(static copy => Seq(copy))
                : Calls.Many(() => Curve.CreateBooleanDifference(first, curves.Others, tolerance), minimum: 0));
            return Operation.Map(
                    union: union,
                    intersection: intersection,
                    difference: difference,
                    split: (from outside in Scopes.Acquired(difference)
                            from inside in Scopes.Acquired(intersection)
                            select new Shapes<Curve>(outside.Values + inside.Values) { Sources = outside.Sources + inside.Sources }).BracketFail())
                .Map(result => new RegionShapes(result.Values) { Sources = result.Sources })
                .Map(result => Operation == SetOperation.Union
                    ? result with {
                        Refused = toSeq(Enumerable.Range(0, curves.All.Count).Except(result.Sources.Flatten()))
                            .Map(static input => (Seq(input), (Error)Fault.Of(RhinoReason.Declined, nameof(SetOperation.Union)))).Strict(),
                    }
                    : result with { Findings = result.Unused(curves.First.Count) });

            IO<Shapes<Curve>> PerFirst(Func<Curve, IO<Seq<Curve>>> step)
                => Scopes.Transfer(curves.First.Map(step)).Map(static groups => Shapes<Curve>.Sourced(groups, static pieces => new Shapes<Curve>(pieces)));
        }
    }

    public sealed record Bounded(Plane Plane) : RegionBoolean {
        public Seq<Point3d> Around { get; init; }

        public bool Merged { get; init; }

        internal IO<RegionShapes> Bound(double tolerance, Seq<Curve> inputs)
            => Scopes.Transfer(Calls.Of(() => Around.IsEmpty
                ? Curve.CreateBooleanRegions(inputs, Plane, Merged, tolerance)
                : Curve.CreateBooleanRegions(inputs, Plane, Around, Merged, tolerance)), Read);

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
                    select new RegionShapes(shapes.Flatten().Strict()) {
                        Projections = Some(found),
                        Planar = Some(new PlanarFigure(Plane) { Regions = outlines }),
                        Regions = shapes.Zip(shapes.Scan(0, static (start, boundaries) => start + boundaries.Count))
                            .Map((row, region) => (Boundary: toSeq(Range(row.Second, row.First.Count)).Strict(), Points: toSeq(owners[region]).Strict())).Strict(),
                        Segments = segments,
                        Sources = segments.Map(static boundary => boundary.Map(static segment => segment.Curve).Distinct().Strict()).Strict(),
                    }).BracketFail();
        }
    }

    public IO<RegionShapes> Run(Conditions conditions, Operands<Curve> curves) => Attempt(conditions, curves).Bind(static made => made.Whole);

    public IO<RegionShapes> Attempt(Conditions conditions, Operands<Curve> curves)
        => Calls.OnGeometry(curves.Held, this switch {
            Combined operation => operation.Combine(conditions.Tolerances.Absolute, curves),
            Bounded bounded => bounded.Bound(conditions.Tolerances.Absolute, curves.All).Map(made => made with { Findings = made.Unused(curves.All.Count) }),
        });
}
