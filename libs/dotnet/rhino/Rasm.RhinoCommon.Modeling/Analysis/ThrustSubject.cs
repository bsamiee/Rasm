using System.ComponentModel.DataAnnotations;
using MathNet.Numerics;
using Rasm.Geometry;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Modeling.Analysis;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ThrustSection(Plane Frame, MasonryRing Ring) {
    public Point3d PointAt(System.Numerics.Complex at) => Frame.PointAt(at.Real, at.Imaginary);

    public Vector3d VectorAt(System.Numerics.Complex force) => Frame.XAxis * force.Real + Frame.YAxis * force.Imaginary;
}

public closed record ThrustSubject {
    public sealed record Ring(Curve Intrados, Curve Extrados, [property: Range(1, int.MaxValue)] int Blocks) : ThrustSubject;

    public sealed record Solids([property: MinLength(2)] Seq<Brep> Blocks) : ThrustSubject;

    [Range(0d, double.MaxValue)]
    public required double Density { get; init; }

    public Seq<(int Block, Point3d At, Vector3d Force)> Loads { get; init; }

    // --- [RUN]

    public IO<ThrustSection> Run(Conditions conditions)
        => IO.lift(Fault.Unless(Density is >= 0d and < double.PositiveInfinity && (this switch {
            Ring ring => ring.Blocks is > 0 and < int.MaxValue,
            Solids solids => solids.Blocks.Count >= 2,
        }), RhinoReason.OutOfRange, this))
            .Bind(_ => this switch {
                Ring ring => Ringed(conditions, ring),
                Solids solids => Stacked(conditions, solids),
            })
            .Bracket();

    private IO<ThrustSection> Ringed(Conditions conditions, Ring ring)
        => Calls.OnGeometry([ring.Intrados, ring.Extrados],
            from frame in IO.lift(() => ring.Intrados.TryGetPlane(out Plane plane, conditions.Tolerances.Absolute) && ring.Extrados.IsInPlane(plane, conditions.Tolerances.Absolute)
                    && plane.ZAxis.IsPerpendicularTo(Vector3d.ZAxis, conditions.Tolerances.Angle)
                ? Upright(ring.Intrados.PointAtStart, Vector3d.CrossProduct(plane.ZAxis, Vector3d.ZAxis))
                : Fault.Of(RhinoReason.Mismatched, (ring.Intrados.ObjectType, ring.Extrados.ObjectType)))
            let spacing = new Spacing.Lengths(toSeq(Generate.LinearSpaced(ring.Blocks + 1, 0d, 1d)))
            let reversed = ring.Intrados.PointAtStart.DistanceTo(ring.Extrados.PointAtStart) > ring.Intrados.PointAtStart.DistanceTo(ring.Extrados.PointAtEnd)
            from stations in IO.lift((spacing.On(conditions.Tolerances, ring.Intrados), spacing.On(conditions.Tolerances, ring.Extrados))
                .Apply((inner, outer) => inner.Zip(reversed ? outer.Rev() : outer).Strict())
                .As()
                .Bind(found => Fault.Unless(found.Count == ring.Blocks + 1, RhinoReason.Declined, ring.Blocks).Map(_ => found)))
            let ends = stations.Map(station => (Inner: ring.Intrados.PointAt(station.First), Outer: ring.Extrados.PointAt(station.Second))).Strict()
            from joints in Scopes.Acquired(Scopes.Transfer(ends.Map(end => Calls.Of(() => new LineCurve(end.Inner, end.Outer)))))
            from regions in Calls.Each(stations.Zip(stations.Tail).Map((block, index) => Region(conditions, ring, block.First, block.Second, joints[index], joints[index + 1])))
            from report in Scopes.Acquired(MassProperties.Area.Run(conditions, regions.Map(static region => new MassSubject(region))))
            from section in IO.lift(Sectioned(conditions, frame,
                ends.Map(end => new Joint(Planar(frame, end.Inner), Planar(frame, end.Outer))),
                report.Parts.Map(static parts => (parts[0].Area, parts[0].Centroid))))
            select section);

    private IO<ThrustSection> Stacked(Conditions conditions, Solids solids)
        => Calls.OnGeometry(solids.Blocks.Map(static GeometryBase (block) => block),
            from report in Scopes.Acquired(MassProperties.Volume.Run(conditions, solids.Blocks.Map(static block => new MassSubject(block))))
            let masses = report.Parts.Map(static parts => (parts[0].Volume, parts[0].Centroid)).Strict()
            from frame in IO.lift(Upright(masses[0].Centroid, masses[^1].Centroid - masses[0].Centroid))
            from outlines in Calls.Each(solids.Blocks.Map((block, index) => Outline(conditions, frame, block, index)))
            from shared in Calls.Each(outlines.Zip(outlines.Tail).Map((pair, index) => new CurveCrossing.WithCurve(pair.Second).Run(conditions, pair.First)
                .Bind(found => IO.lift(Shared(found, index + 1)))))
            from first in Springing(conditions, outlines[0], shared[0], 0)
            from last in Springing(conditions, outlines[^1], shared[^1], outlines.Count - 1)
            let ends = first.Cons(shared).Add(last).Map(end => new Joint(Planar(frame, end.First), Planar(frame, end.Second))).Strict()
            let chained = ends.Tail.Scan(ends[0], static (previous, end) =>
                    System.Numerics.Complex.Abs(end.Intrados - previous.Intrados) <= System.Numerics.Complex.Abs(end.Extrados - previous.Intrados) ? end : new Joint(end.Extrados, end.Intrados))
                .Strict()
            from section in IO.lift(Sectioned(conditions, frame,
                Reach(chained.Map(static joint => joint.Intrados)) <= Reach(chained.Map(static joint => joint.Extrados))
                    ? chained
                    : chained.Map(static joint => new Joint(joint.Extrados, joint.Intrados)).Strict(),
                masses))
            select section);

    private Fin<ThrustSection> Sectioned(Conditions conditions, Plane frame, Seq<Joint> joints, Seq<(double Measure, Point3d Centroid)> masses)
        => from weights in masses.Traverse(mass => Load.Weight(mass.Measure, Planar(frame, mass.Centroid), Density)).As()
           from placed in Loads.Traverse(load => Conversions.Within(load.Block, masses.Count)).As()
           let applied = Loads.ToLookup(static load => load.Block, load => new Load(Planar(frame, load.At), Planar(frame, load.Force)))
           from ring in MasonryRing.Validated(joints, weights.Map((weight, block) => weight.Cons(toSeq(applied[block]))),
                   conditions.Tolerances.Absolute)
           select new ThrustSection(frame, ring);

    // --- [SECTIONS]

    private static IO<Curve> Region(Conditions conditions, Ring ring, (double Intrados, double Extrados) start, (double Intrados, double Extrados) end, Curve opening, Curve closing)
        => from intrados in Scopes.Acquired(Calls.Of(() => ring.Intrados.Trim(start.Intrados, end.Intrados)))
           from extrados in Scopes.Acquired(Calls.Of(() => ring.Extrados.Trim(double.Min(start.Extrados, end.Extrados), double.Max(start.Extrados, end.Extrados))))
           from joined in Scopes.Acquired(Calls.Many(() => Curve.JoinCurves([intrados, closing, extrados, opening], conditions.Tolerances.Absolute)))
           from region in IO.lift(joined is [{ IsClosed: true } only] ? Fin.Succ(only) : Fault.Of(RhinoReason.Declined, (start, end, joined.Count)))
           select region;

    private static IO<Curve> Outline(Conditions conditions, Plane frame, Brep block, int index)
        => from answer in IO.lift(() => (Accepted: Intersection.BrepPlane(block, frame, conditions.Tolerances.Absolute, out Curve[] curves, out _), Curves: curves))
           from joined in Scopes.Acquired(Calls.Many(() => answer.Curves, minimum: 0))
           from cut in IO.lift(Fault.Unless(answer.Accepted, RhinoReason.Declined, frame, index))
           from outline in IO.lift(joined is [{ IsClosed: true } only] ? Fin.Succ(only) : Fault.Of(RhinoReason.Mismatched, joined.Count, index))
           select outline;

    private static Fin<(Point3d First, Point3d Second)> Shared(CurveEvents found, int index)
        => found.Events
                .Bind(static crossing => crossing switch {
                    CurveEvent.Overlap overlap => Seq(overlap.OnCurve.Start, overlap.OnCurve.End),
                    CurveEvent.Touch => [],
                })
                .Strict() switch {
            { IsEmpty: false } ends => ends.Bind(first => ends.Map(second => (First: first, Second: second))).MaxBy(static pair => pair.First.DistanceToSquared(pair.Second)),
                    _ => Fault.Of(RhinoReason.Missing, found.Events.Count, index),
                };

    private static IO<(Point3d First, Point3d Second)> Springing(Conditions conditions, Curve outline, (Point3d First, Point3d Second) joint, int index)
        => from segments in Scopes.Acquired(Calls.Many(outline.DuplicateSegments))
           let along = joint.Second - joint.First
           from valid in IO.lift(Fault.Unless(along.Length > conditions.Tolerances.Absolute, RhinoReason.Missing, joint, index))
           from face in IO.lift(Optional(segments
                   .Filter(segment => segment.IsLinear(conditions.Tolerances.Absolute)
                       && segment.PointAtStart.DistanceTo(segment.PointAtEnd) > conditions.Tolerances.Absolute
                       && new Line(joint.First, joint.Second).DistanceTo(segment.PointAt(segment.Domain.Mid), limitToFiniteSegment: true) > conditions.Tolerances.Absolute)
                   .MaxBy(segment => double.Abs((segment.PointAtEnd - segment.PointAtStart) * along) / (segment.PointAtStart.DistanceTo(segment.PointAtEnd) * along.Length)))
               .ToFin(Fault.Of(RhinoReason.Missing, segments.Count, index)))
           select (face.PointAtStart, face.PointAtEnd);

    private static double Reach(Seq<System.Numerics.Complex> points) => points.Zip(points.Tail).Sum(static pair => System.Numerics.Complex.Abs(pair.Second - pair.First));

    private static Fin<Plane> Upright(Point3d origin, Vector3d horizontal)
        => new Plane(origin, new Vector3d(horizontal.X, horizontal.Y, 0d), Vector3d.ZAxis) switch {
            { IsValid: true } frame => frame,
            _ => Fault.Of(RhinoReason.Mismatched, horizontal),
        };

    private static System.Numerics.Complex Planar(Plane frame, Point3d point) => Planar(frame, point - frame.Origin);

    private static System.Numerics.Complex Planar(Plane frame, Vector3d vector) => new(vector * frame.XAxis, vector * frame.YAxis);
}
