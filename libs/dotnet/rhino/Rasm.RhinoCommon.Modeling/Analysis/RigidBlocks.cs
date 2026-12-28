using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Geometry.Statics;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Placement;

namespace Rasm.RhinoCommon.Modeling.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ThrustSection(Plane Frame, RigidBlockRing Ring) {
    public Point3d PointAt(System.Numerics.Complex at) => Frame.PointAt(at.Real, at.Imaginary);

    public Vector3d VectorAt(System.Numerics.Complex force) => Frame.XAxis * force.Real + Frame.YAxis * force.Imaginary;
}

[Description("Blocks that carry each other in one upright plane, with their own weight and what is laid on them, read from the rails of a ring or from solids that touch")]
public sealed record RigidBlocks([property: Range(0d, double.MaxValue)] double Density) {
    public Seq<(int Block, Point3d At, Vector3d Force)> Loads { get; init; }

    private Fin<Unit> Counted(int blocks, int least)
        => Fault.Unless(Density is >= 0d and < double.PositiveInfinity && blocks >= least && blocks < int.MaxValue, RhinoReason.OutOfRange, (Density, blocks));

    public IO<ThrustSection> Run(Conditions conditions, (Curve Intrados, Curve Extrados) ring, int blocks)
        => Calls.OnGeometry([ring.Intrados, ring.Extrados], (
            from counted in IO.lift(Counted(blocks, 1))
            from open in IO.lift(() => Fault.Unless(!ring.Intrados.IsClosed && !ring.Extrados.IsClosed, RhinoReason.Mismatched, nameof(Curve.IsClosed)))
            from frame in IO.lift(() => ring.Intrados.TryGetPlane(out Plane plane, conditions.Tolerances.Absolute) && ring.Extrados.IsInPlane(plane, conditions.Tolerances.Absolute)
                    && plane.ZAxis.IsPerpendicularTo(Vector3d.ZAxis, conditions.Tolerances.Angle)
                ? Upright(ring.Intrados.PointAtStart, Vector3d.CrossProduct(plane.ZAxis, Vector3d.ZAxis))
                : Fault.Of(RhinoReason.Mismatched, (ring.Intrados.ObjectType, ring.Extrados.ObjectType)))
            from outlines in Scopes.Acquired(new RailOutlines(new Spacing.Count(blocks + 1)).Run(conditions, ring))
            from masses in MassProperties.Area.Measure(conditions, outlines.Geometry, static mass => (mass.Area, mass.Centroid))
            from section in IO.lift(Sectioned(conditions, frame, outlines.Cuts.Map(cut => new Joint(cut.Line.From.ToComplex(frame), cut.Line.To.ToComplex(frame))), masses))
            select section).Bracket());

    [Description("Blocks in the order they stand. Without a section, the upright plane through the middle of the first and the last is taken")]
    public IO<ThrustSection> Run(Conditions conditions, Seq<Brep> blocks, Option<Plane> through = default, Option<Point3d> intradosAtStart = default)
        => Calls.OnGeometry(blocks.Map(static GeometryBase (block) => block), (
            from counted in IO.lift(Counted(blocks.Count, 2))
            from closed in IO.lift(() => Calls.Each(blocks, static (block, index) => Fault.Unless(block.IsSolid, RhinoReason.Mismatched, block.ObjectType, index)))
            from masses in MassProperties.Volume.Measure(conditions, blocks.Map(static GeometryBase (block) => block), static mass => (Measure: double.Abs(mass.Volume), mass.Centroid))
            from frame in IO.lift(through.Match(
                Some: plane => Fault.Unless(plane.IsValid && plane.ZAxis.IsPerpendicularTo(Vector3d.ZAxis, conditions.Tolerances.Angle), RhinoReason.Mismatched, plane)
                    .Bind(_ => Upright(plane.Origin, Vector3d.CrossProduct(Vector3d.ZAxis, plane.ZAxis))),
                None: () => Upright(masses[0].Centroid, masses[^1].Centroid - masses[0].Centroid)))
            from outlines in Calls.Each(blocks.Map((block, index) => Outline(conditions, frame, block, index)))
            from shared in Calls.Each(outlines.Zip(outlines.Tail).Map((pair, index) => Scopes.Acquired(new Crossing(pair.Second).Run(conditions, pair.First))
                .Bind(found => IO.lift(() => Shared(conditions.Tolerances.Absolute, found, index + 1)))))
            from first in Springing(conditions, outlines[0], shared[0], 0)
            from last in Springing(conditions, outlines[^1], shared[^1], outlines.Count - 1)
            let ends = first.Cons(shared).Add(last).Map(end => new Joint(end.First.ToComplex(frame), end.Second.ToComplex(frame))).Strict()
            let travel = ends.Zip(ends.Tail, static (first, next) => next.Middle - first.Middle).Strict()
            let ordered = ends.Zip(travel.Add(travel[^1]), static (joint, along) =>
                (System.Numerics.Complex.Conjugate(along) * joint.Span).Imaginary > 0d ? joint : Reversed(joint)).Strict()
            from reverse in IO.lift(intradosAtStart.Match(
                Some: point => Fault.Unless(point.IsValid && double.Abs(frame.DistanceTo(point)) <= conditions.Tolerances.Absolute, RhinoReason.Mismatched, point)
                    .Bind<bool>(_ => point.ToComplex(frame) switch {
                        var at when System.Numerics.Complex.Abs(ordered[0].Intrados - at) <= conditions.Tolerances.Absolute => false,
                        var at when System.Numerics.Complex.Abs(ordered[0].Extrados - at) <= conditions.Tolerances.Absolute => true,
                        _ => Fault.Of(RhinoReason.Mismatched, point),
                    }),
                None: () => ordered[^1].Middle.Real < ordered[0].Middle.Real))
            from section in IO.lift(Sectioned(conditions, frame, reverse ? ordered.Map(Reversed).Strict() : ordered, masses))
            select section).Bracket());

    private Fin<ThrustSection> Sectioned(Conditions conditions, Plane frame, Seq<Joint> joints, Seq<(double Measure, Point3d Centroid)> masses)
        => from weights in Calls.Each(masses, (mass, index) => Load.Weight(mass.Measure, mass.Centroid.ToComplex(frame), Density)
               .MapFail(error => Fault.Contextualize(error, RhinoReason.Invalid, mass, index)))
           from placed in Calls.Each(Loads, (load, index) =>
               from block in Conversions.Within(load.Block, masses.Count)
               from valid in Fault.Unless(load.At.IsValid && load.Force.IsValid, RhinoReason.Invalid, load, index)
               from planar in Fault.Unless(double.Abs(frame.DistanceTo(load.At)) <= conditions.Tolerances.Absolute
                   && double.Abs(load.Force * frame.ZAxis) <= conditions.Tolerances.Relative * load.Force.Length, RhinoReason.Mismatched, load, index)
               select load)
           let applied = placed.ToLookup(static load => load.Block, load => new Load(load.At.ToComplex(frame), load.Force.ToComplex(frame)))
           from ring in RigidBlockRing.Validated(joints, weights.Map((weight, block) => weight.Cons(toSeq(applied[block]))), conditions.Tolerances.Absolute)
               .MapFail(error => Fault.Contextualize(error, RhinoReason.Invalid, joints))
           select new ThrustSection(frame, ring);

    private static IO<Curve> Outline(Conditions conditions, Plane frame, Brep block, int index)
        => Scopes.Acquired(new Crossing(frame).Run(conditions, block))
            .Bind(section => IO.lift(section.Values is [{ IsClosed: true } only] ? Fin.Succ(only) : Fault.Of(RhinoReason.Mismatched, section.Values.Count, index)));

    private static Fin<(Point3d First, Point3d Second)> Shared(double tolerance, CrossingShapes found, int index)
        => from longest in toSeq(found.Contacts.Filter(static contact => contact.Curve.IsSome).OrderByDescending(static contact => contact.Start.DistanceToSquared(contact.End))).Head
               .ToFin(Fault.Of(RhinoReason.Missing, found.Contacts.Count, index))
           let axis = new Line(longest.Start, longest.End)
           from span in Fault.Unless(axis.IsValid, RhinoReason.Missing, axis, index)
           from segments in Calls.Each(found.Values, (bed, _) => Along(bed, axis, tolerance, index))
           let ordered = toSeq(segments.OrderBy(static interval => interval.T0)).Strict()
           let allowance = tolerance / axis.Length
           from end in ordered.Tail.FoldM(ordered[0].T1, (reach, next) => Fault.Unless(next.T0 <= reach + allowance, RhinoReason.Mismatched, ordered, index)
               .Map(_ => double.Max(reach, next.T1))).As()
           select (axis.PointAt(ordered[0].T0), axis.PointAt(end));

    private static Fin<Interval> Along(Curve bed, Line axis, double tolerance, int index) {
        (Point3d first, Point3d last) = (bed.PointAtStart, bed.PointAtEnd);
        (double from, double to) = (axis.ClosestParameter(first), axis.ClosestParameter(last));
        return Fault.Unless((bed.IsLinear(tolerance) || bed.IsShort(tolerance)) && axis.DistanceTo(first, limitToFiniteSegment: false) <= tolerance
                && axis.DistanceTo(last, limitToFiniteSegment: false) <= tolerance, RhinoReason.Mismatched, bed.ObjectType, index)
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
}
