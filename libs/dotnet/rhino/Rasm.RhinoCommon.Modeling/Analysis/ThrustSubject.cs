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

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record ThrustSubject {
    public sealed record Ring(Curve Intrados, Curve Extrados, [property: Range(1, int.MaxValue)] int Blocks) : ThrustSubject;

    public sealed record Solids(Seq<Brep> Blocks) : ThrustSubject;

    [Range(0d, double.MaxValue)]
    public required double Density { get; init; }

    public Seq<(int Block, Point3d At, Vector3d Force)> Loads { get; init; }

    // --- [RUN]

    public IO<ThrustSection> Run(Conditions conditions)
        => IO.lift(Fault.Unless(Validator.TryValidateObject(this, new(this), validationResults: null, validateAllProperties: true), RhinoReason.OutOfRange, this))
            .Bind(_ => this switch {
                Ring ring => Ringed(conditions, ring),
                Solids solids => Stacked(conditions, solids),
            })
            .Bracket();

    private IO<ThrustSection> Ringed(Conditions conditions, Ring ring)
        => Products.OnGeometry([ring.Intrados, ring.Extrados],
            from frame in IO.lift(ring.Intrados.TryGetPlane(out Plane plane, conditions.Tolerances.Absolute) && ring.Extrados.IsInPlane(plane, conditions.Tolerances.Absolute)
                    && plane.ZAxis.IsPerpendicularTo(Vector3d.ZAxis, conditions.Tolerances.Angle)
                ? Upright(ring.Intrados.PointAtStart, Vector3d.CrossProduct(plane.ZAxis, Vector3d.ZAxis))
                : Fault.Of(RhinoReason.Mismatched, (ring.Intrados.ObjectType, ring.Extrados.ObjectType)))
            let fractions = toSeq(Generate.LinearSpaced(ring.Blocks + 1, 0d, 1d))
            let reversed = ring.Intrados.PointAtStart.DistanceTo(ring.Extrados.PointAtStart) > ring.Intrados.PointAtStart.DistanceTo(ring.Extrados.PointAtEnd)
            from stations in IO.lift((new Spacing.Lengths(fractions).On(conditions.Tolerances, ring.Intrados), new Spacing.Lengths(fractions).On(conditions.Tolerances, ring.Extrados))
                .Apply((inner, outer) => inner.Zip(reversed ? outer.Rev() : outer).Strict())
                .As()
                .Bind(found => Fault.Unless(found.Count == ring.Blocks + 1, RhinoReason.Declined, ring.Blocks).Map(_ => found)))
            from regions in Products.Acquired(Products.Transfer(stations.Zip(stations.Tail).Map(block => Region(conditions, ring, block.First, block.Second))))
            from report in Products.Acquired(MassProperties.Area.Run(conditions, regions.Map(static region => new MassSubject(region))))
            from section in IO.lift(Sectioned(conditions, frame,
                stations.Map(station => new Joint(Planar(frame, ring.Intrados.PointAt(station.First)), Planar(frame, ring.Extrados.PointAt(station.Second)))),
                report.Parts.Map(static parts => (parts[0].Area, parts[0].Centroid))))
            select section);

    private IO<ThrustSection> Stacked(Conditions conditions, Solids solids)
        => Products.OnGeometry(solids.Blocks.Map(static GeometryBase (block) => block),
            from report in Products.Acquired(MassProperties.Volume.Run(conditions, solids.Blocks.Map(static block => new MassSubject(block))))
            let masses = report.Parts.Map(static parts => (parts[0].Volume, parts[0].Centroid)).Strict()
            from frame in IO.lift(Fault.Unless(masses.Count >= 2, RhinoReason.Mismatched, masses.Count).Bind(_ => Upright(masses[0].Centroid, masses[^1].Centroid - masses[0].Centroid)))
            from outlines in Products.Acquired(Products.Transfer(solids.Blocks.Map((block, index) => Outline(conditions, frame, block, index))))
            from shared in Products.Each(outlines.Zip(outlines.Tail).Map((pair, index) => new CurveCrossing.WithCurve(pair.Second).Run(conditions, pair.First)
                .Bind(found => IO.lift(Shared(found, index + 1)))))
            from first in Springing(conditions, outlines[0], shared[0], 0)
            from last in Springing(conditions, outlines[^1], shared[^1], outlines.Count - 1)
            from section in IO.lift(Sectioned(conditions, frame, Oriented(first.Cons(shared).Add(last).Map(ends => (Planar(frame, ends.First), Planar(frame, ends.Second)))), masses))
            select section);

    private Fin<ThrustSection> Sectioned(Conditions conditions, Plane frame, Seq<Joint> joints, Seq<(double Measure, Point3d Centroid)> masses)
        => from weights in masses.Map(mass => Load.Weight(mass.Measure, Planar(frame, mass.Centroid), Density)).Traverse(identity).As()
           from placed in Loads.Traverse(load => Conversions.Within(load.Block, masses.Count)).As()
           from ring in MasonryRing.Validated(joints, weights.Map((weight, block) => weight.Cons(Loads
                       .Filter(load => load.Block == block)
                       .Map(load => new Load(Planar(frame, load.At), new System.Numerics.Complex(load.Force * frame.XAxis, load.Force * frame.YAxis))))),
                   conditions.Tolerances.Absolute)
           select new ThrustSection(frame, ring);

    // --- [SECTIONS]

    private static IO<Curve> Region(Conditions conditions, Ring ring, (double Intrados, double Extrados) start, (double Intrados, double Extrados) end)
        => from intrados in Products.Acquired(Products.Of(() => ring.Intrados.Trim(start.Intrados, end.Intrados)))
           from extrados in Products.Acquired(Products.Of(() => ring.Extrados.Trim(double.Min(start.Extrados, end.Extrados), double.Max(start.Extrados, end.Extrados))))
           from opening in Products.Acquired(Products.Of<Curve>(() => new LineCurve(ring.Intrados.PointAt(start.Intrados), ring.Extrados.PointAt(start.Extrados))))
           from closing in Products.Acquired(Products.Of<Curve>(() => new LineCurve(ring.Intrados.PointAt(end.Intrados), ring.Extrados.PointAt(end.Extrados))))
           from joined in Products.Acquired(Products.Many(() => Curve.JoinCurves([intrados, closing, extrados, opening], conditions.Tolerances.Absolute)))
           from region in IO.lift(joined is [{ IsClosed: true } only] ? Fin.Succ(only) : Fault.Of(RhinoReason.Declined, (start, end, joined.Count)))
           select region;

    private static IO<Curve> Outline(Conditions conditions, Plane frame, Brep block, int index)
        => from cut in Products.Acquired(Products.Many(() => Intersection.BrepPlane(block, frame, conditions.Tolerances.Absolute, out Curve[] curves, out _) ? curves : null))
           from joined in Products.Acquired(Products.Many(() => Curve.JoinCurves(cut, conditions.Tolerances.Absolute)))
           from outline in IO.lift(joined is [{ IsClosed: true } only] ? Fin.Succ(only) : Fault.Of(RhinoReason.Mismatched, joined.Count, index))
           select outline;

    private static Fin<(Point3d First, Point3d Second)> Shared(CurveEvents found, int index)
        => Optional(found.Events
                .Bind(static crossing => crossing switch {
                    CurveEvent.Overlap overlap => Seq(overlap.OnCurve.Start, overlap.OnCurve.End),
                    CurveEvent.Touch => [],
                })
                .Strict() is var ends && !ends.IsEmpty
                ? ends.Bind(first => ends.Map(second => (First: first, Second: second))).MaxBy(static pair => pair.First.DistanceTo(pair.Second))
                : default((Point3d First, Point3d Second)?))
            .ToFin(Fault.Of(RhinoReason.Missing, found.Events.Count, index));

    private static IO<(Point3d First, Point3d Second)> Springing(Conditions conditions, Curve outline, (Point3d First, Point3d Second) joint, int index)
        => from segments in Products.Acquired(Products.Many(outline.DuplicateSegments))
           let along = joint.Second - joint.First
           from face in IO.lift(Optional(segments
                   .Filter(segment => segment.IsLinear(conditions.Tolerances.Absolute)
                       && new Line(joint.First, joint.Second).DistanceTo(segment.PointAt(segment.Domain.Mid), limitToFiniteSegment: true) > conditions.Tolerances.Absolute)
                   .MaxBy(segment => double.Abs((segment.PointAtEnd - segment.PointAtStart) * along) / (segment.PointAtStart.DistanceTo(segment.PointAtEnd) * along.Length)))
               .ToFin(Fault.Of(RhinoReason.Missing, segments.Count, index)))
           select (face.PointAtStart, face.PointAtEnd);

    private static Seq<Joint> Oriented(Seq<(System.Numerics.Complex First, System.Numerics.Complex Second)> ends) {
        Seq<Joint> chained = ends.Tail.Fold(Seq(new Joint(ends[0].First, ends[0].Second)), static (held, end) =>
            held.Add(System.Numerics.Complex.Abs(end.First - held[^1].Intrados) <= System.Numerics.Complex.Abs(end.Second - held[^1].Intrados) ? new Joint(end.First, end.Second) : new Joint(end.Second, end.First)));
        return Reach(chained.Map(static joint => joint.Intrados)) <= Reach(chained.Map(static joint => joint.Extrados))
            ? chained
            : chained.Map(static joint => new Joint(joint.Extrados, joint.Intrados)).Strict();
    }

    private static double Reach(Seq<System.Numerics.Complex> points) => points.Zip(points.Tail).Sum(static pair => System.Numerics.Complex.Abs(pair.Second - pair.First));

    private static Fin<Plane> Upright(Point3d origin, Vector3d horizontal)
        => new Plane(origin, new Vector3d(horizontal.X, horizontal.Y, 0d), Vector3d.ZAxis) switch {
            { IsValid: true } frame => frame,
            _ => Fault.Of(RhinoReason.Mismatched, horizontal),
        };

    private static System.Numerics.Complex Planar(Plane frame, Point3d point) => new((point - frame.Origin) * frame.XAxis, (point - frame.Origin) * frame.YAxis);
}
