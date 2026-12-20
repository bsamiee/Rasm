using System.ComponentModel.DataAnnotations;
using MathNet.Numerics;
using Rasm.Geometry.Statics;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Modeling.Planar;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Modeling.Analysis;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ThrustSection(Plane Frame, MasonryRing Ring) {
    public Point3d PointAt(System.Numerics.Complex at) => Frame.PointAt(at.Real, at.Imaginary);

    public Vector3d VectorAt(System.Numerics.Complex force) => Frame.XAxis * force.Real + Frame.YAxis * force.Imaginary;
}

public closed record ThrustSubject {
    public sealed record Ring(Curve Intrados, Curve Extrados, [property: Range(1, int.MaxValue)] int Blocks) : ThrustSubject;

    public sealed record Solids([property: MinLength(2)] Seq<Brep> Blocks) : ThrustSubject {
        public Option<Plane> Section { get; init; }

        public Option<Point3d> IntradosAtStart { get; init; }
    }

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
            from open in IO.lift(() => Fault.Unless(!ring.Intrados.IsClosed && !ring.Extrados.IsClosed, RhinoReason.Mismatched, nameof(Curve.IsClosed)))
            from frame in IO.lift(() => ring.Intrados.TryGetPlane(out Plane plane, conditions.Tolerances.Absolute) && ring.Extrados.IsInPlane(plane, conditions.Tolerances.Absolute)
                    && plane.ZAxis.IsPerpendicularTo(Vector3d.ZAxis, conditions.Tolerances.Angle)
                ? Upright(ring.Intrados.PointAtStart, Vector3d.CrossProduct(plane.ZAxis, Vector3d.ZAxis))
                : Fault.Of(RhinoReason.Mismatched, (ring.Intrados.ObjectType, ring.Extrados.ObjectType)))
            from stations in IO.lift(new Spacing.Lengths(toSeq(Generate.LinearSpaced(ring.Blocks + 1, 0d, 1d))).On(conditions.Tolerances, ring.Intrados)
                .Bind(found => Fault.Unless(found.Count == ring.Blocks + 1, RhinoReason.Declined, ring.Blocks).Map(_ => found)))
            from cuts in Calls.Each(stations.Map((station, index) => {
                Point3d inner = ring.Intrados.PointAt(station);
                return RailOutlines.Crossing(conditions, ring.Extrados, new Line(inner, Vector3d.CrossProduct(frame.ZAxis, ring.Intrados.TangentAt(station))), inner, index)
                    .Map(outer => (Inner: station, Outer: outer.Parameter));
            }))
            from regions in Scopes.Acquired(RailOutlines.AtParameters(conditions, (ring.Intrados, ring.Extrados), cuts))
            from masses in MassProperties.Area.Measure(conditions, regions.Geometry, static mass => (mass.Area, mass.Centroid))
            from section in IO.lift(Sectioned(conditions, frame,
                cuts.Map(cut => new Joint(Planar(frame, ring.Intrados.PointAt(cut.Inner)), Planar(frame, ring.Extrados.PointAt(cut.Outer)))), masses))
            select section);

    private IO<ThrustSection> Stacked(Conditions conditions, Solids solids)
        => Calls.OnGeometry(solids.Blocks.Map(static GeometryBase (block) => block),
            from closed in IO.lift(() => Calls.Each(solids.Blocks, static (block, index) => Fault.Unless(block.IsSolid, RhinoReason.Mismatched, block.ObjectType, index)))
            from masses in MassProperties.Volume.Measure(conditions, solids.Blocks.Map(static GeometryBase (block) => block),
                static mass => (Measure: double.Abs(mass.Volume), mass.Centroid))
            from frame in IO.lift(solids.Section.Match(
                Some: plane => Fault.Unless(plane.IsValid && plane.ZAxis.IsPerpendicularTo(Vector3d.ZAxis, conditions.Tolerances.Angle), RhinoReason.Mismatched, plane)
                    .Bind(_ => Upright(plane.Origin, Vector3d.CrossProduct(Vector3d.ZAxis, plane.ZAxis))),
                None: () => Upright(masses[0].Centroid, masses[^1].Centroid - masses[0].Centroid)))
            from outlines in Calls.Each(solids.Blocks.Map((block, index) => Outline(conditions, frame, block, index)))
            from shared in Calls.Each(outlines.Zip(outlines.Tail).Map((pair, index) => new CurveCrossing.WithCurve(pair.Second).Run(conditions, pair.First)
                .Bind(found => IO.lift(() => Shared(conditions.Tolerances.Absolute, pair.First, found, index + 1)))))
            from first in Springing(conditions, outlines[0], shared[0], 0)
            from last in Springing(conditions, outlines[^1], shared[^1], outlines.Count - 1)
            let ends = first.Cons(shared).Add(last).Map(end => new Joint(Planar(frame, end.First), Planar(frame, end.Second))).Strict()
            let travel = ends.Zip(ends.Tail, static (first, next) => next.Middle - first.Middle).Strict()
            let ordered = ends.Zip(travel.Add(travel[^1]), static (joint, along) =>
                (System.Numerics.Complex.Conjugate(along) * joint.Span).Imaginary > 0d ? joint : Reversed(joint)).Strict()
            from reverse in IO.lift(solids.IntradosAtStart.Match<Fin<bool>>(
                Some: point => Fault.Unless(point.IsValid && double.Abs(frame.DistanceTo(point)) <= conditions.Tolerances.Absolute, RhinoReason.Mismatched, point)
                    .Bind<bool>(_ => Planar(frame, point) switch {
                        var at when System.Numerics.Complex.Abs(ordered[0].Intrados - at) <= conditions.Tolerances.Absolute => false,
                        var at when System.Numerics.Complex.Abs(ordered[0].Extrados - at) <= conditions.Tolerances.Absolute => true,
                        _ => Fault.Of(RhinoReason.Mismatched, point),
                    }),
                None: () => ordered[^1].Middle.Real < ordered[0].Middle.Real))
            from section in IO.lift(Sectioned(conditions, frame, reverse ? ordered.Map(Reversed).Strict() : ordered, masses))
            select section);

    private Fin<ThrustSection> Sectioned(Conditions conditions, Plane frame, Seq<Joint> joints, Seq<(double Measure, Point3d Centroid)> masses)
        => from weights in Calls.Each(masses, (mass, index) => Load.Weight(mass.Measure, Planar(frame, mass.Centroid), Density)
               .MapFail(error => Fault.Contextualize(error, RhinoReason.Invalid, mass, index)))
           from placed in Calls.Each(Loads, (load, index) =>
               from block in Conversions.Within(load.Block, masses.Count)
               from valid in Fault.Unless(load.At.IsValid && load.Force.IsValid, RhinoReason.Invalid, load, index)
               from planar in Fault.Unless(double.Abs(frame.DistanceTo(load.At)) <= conditions.Tolerances.Absolute
                   && double.Abs(load.Force * frame.ZAxis) <= conditions.Tolerances.Relative * load.Force.Length, RhinoReason.Mismatched, load, index)
               select load)
           let applied = placed.ToLookup(static load => load.Block, load => new Load(Planar(frame, load.At), Planar(frame, load.Force)))
           from ring in MasonryRing.Validated(joints, weights.Map((weight, block) => weight.Cons(toSeq(applied[block]))), conditions.Tolerances.Absolute)
               .MapFail(error => Fault.Contextualize(error, RhinoReason.Invalid, joints))
           select new ThrustSection(frame, ring);

    // --- [SECTIONS]

    private static IO<Curve> Outline(Conditions conditions, Plane frame, Brep block, int index)
        => Scopes.Acquired(Shapes<Curve>.Accepted(() => (
                Intersection.BrepPlane(block, frame, conditions.Tolerances.Absolute, joinCurves: true, out Curve[] curves, out _), [.. curves ?? []]), frame, minimum: 0, index))
            .Bind(joined => IO.lift(joined is [{ IsClosed: true } only] ? Fin.Succ(only) : Fault.Of(RhinoReason.Mismatched, joined.Count, index)));

    private static Fin<(Point3d First, Point3d Second)> Shared(double tolerance, Curve outline, CurveEvents found, int index)
        => from complete in Fault.Unless(found.Invalid.IsEmpty, RhinoReason.Invalid, found.Invalid, index)
           let overlaps = toSeq(found.Events.OfType<CurveEvent.Overlap>()).Strict()
           from longest in Optional(overlaps.MaxBy(static overlap => overlap.OnCurve.Start.DistanceToSquared(overlap.OnCurve.End)))
               .ToFin(Fault.Of(RhinoReason.Missing, found.Events.Count, index))
           let axis = new Line(longest.OnCurve.Start, longest.OnCurve.End)
           from span in Fault.Unless(axis.IsValid, RhinoReason.Missing, axis, index)
           from segments in Calls.Each(overlaps, (overlap, _) => Bed(outline, overlap, axis, tolerance, index))
           let ordered = toSeq(segments.OrderBy(static interval => interval.T0)).Strict()
           let allowance = tolerance / axis.Length
           from end in ordered.Tail.FoldM(ordered[0].T1, (reach, next) => Fault.Unless(next.T0 <= reach + allowance, RhinoReason.Mismatched, ordered, index)
               .Map(_ => double.Max(reach, next.T1))).As()
           select (axis.PointAt(ordered[0].T0), axis.PointAt(end));

    private static Fin<Interval> Bed(Curve outline, CurveEvent.Overlap overlap, Line axis, double tolerance, int index) {
        using Curve? piece = outline.Trim(overlap.Domain);
        (Point3d first, Point3d last) = overlap.OnCurve;
        (double from, double to) = (axis.ClosestParameter(first), axis.ClosestParameter(last));
        return Fault.Unless(piece is not null && (piece.IsLinear(tolerance) || piece.IsShort(tolerance)) && axis.DistanceTo(first, limitToFiniteSegment: false) <= tolerance
                && axis.DistanceTo(last, limitToFiniteSegment: false) <= tolerance, RhinoReason.Mismatched, overlap, index)
            .Map(_ => new Interval(double.Min(from, to), double.Max(from, to)));
    }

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

    private static Joint Reversed(Joint joint) => new(joint.Extrados, joint.Intrados);

    private static Fin<Plane> Upright(Point3d origin, Vector3d horizontal)
        => new Plane(origin, new Vector3d(horizontal.X, horizontal.Y, 0d), Vector3d.ZAxis) switch {
            { IsValid: true } frame => frame,
            _ => Fault.Of(RhinoReason.Mismatched, horizontal),
        };

    private static System.Numerics.Complex Planar(Plane frame, Point3d point) => Planar(frame, point - frame.Origin);

    private static System.Numerics.Complex Planar(Plane frame, Vector3d vector) => new(vector * frame.XAxis, vector * frame.YAxis);
}
