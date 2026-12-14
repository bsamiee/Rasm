using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rhino.Geometry.Intersect;

namespace Arches;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject]
[ValidationError<Fault<ArchReason>>]
internal sealed partial class ArchSpan {
    public Point3d Start { get; }
    public Point3d End { get; }
    public Vector3d Normal { get; }

    public Line Baseline => new(Start, End);

    public Plane Frame => Facing(1d);

    public Plane Facing(double rise) => Framed(Start, End, double.CopySign(1d, rise) * Normal);

    public static Fin<ArchSpan> Validated(Point3d start, Point3d end, Vector3d normal)
        => TryCreate(start, end, normal, out ArchSpan? span, out Fault<ArchReason>? fault) ? span : fault;

    public double Rise(Point3d cursor) => (cursor - Frame.Origin) * Frame.YAxis;

    static partial void ValidateFactoryArguments(ref Fault<ArchReason>? validationError, ref Point3d start, ref Point3d end, ref Vector3d normal) {
        Plane frame = Framed(start, end, normal);
        validationError = frame.IsValid ? null : Fault.Of(ArchReason.Degenerate, (start, end, normal));
        normal = frame.ZAxis;
    }

    private static Plane Framed(Point3d start, Point3d end, Vector3d normal)
        => new(new Line(start, end).PointAt(0.5), end - start, Vector3d.CrossProduct(normal, end - start));
}

internal sealed record ArchFrame(Plane Plane, double Length) {
    public Point3d At(System.Numerics.Complex at) => Plane.PointAt(at.Real * Length, at.Imaginary * Length);

    public Arc Placed(ArchArc arc) => new(At(arc.Start), At(arc.At(0.5)), At(arc.End));
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
internal abstract partial record Intrados {
    public abstract IO<Curve> Soffit(ArchFrame frame);

    public virtual IO<Curve> Bedding(ArchFrame frame) => Soffit(frame);

    public abstract IO<Curve> Extrados(Tolerances tolerances, ArchFrame frame, double height);

    public virtual Fin<Unit> Fits(double length, ArchBody body) => unit;

    public sealed record Struck(Seq<ArchArc> Arcs, Seq<ArchArc> Enclosure) : Intrados {
        public override IO<Curve> Soffit(ArchFrame frame) => Line(frame, Arcs);

        public override IO<Curve> Bedding(ArchFrame frame) => Line(frame, Enclosure);

        public override IO<Curve> Extrados(Tolerances tolerances, ArchFrame frame, double height)
            => IO.lift(ArchArc.Offset(Enclosure, height / frame.Length)).Bind(arcs => Line(frame, arcs));

        public override Fin<Unit> Fits(double length, ArchBody body)
            => body.Ring.Cons(body.CrownRing.ToSeq()).TraverseM(height => ArchArc.Offset(Enclosure, height / length)).As().Map(static _ => unit);

        private static IO<Curve> Line(ArchFrame frame, Seq<ArchArc> half)
            => ArchArc.Merged(half + half.Rev().Map(static arc => arc.Mirrored)) switch {
                [var only] => Products.Of<Curve>(() => new ArcCurve(frame.Placed(only))),
                var arcs => ArchGeometry.Chained(line => arcs.ForAll(arc => line.Append(frame.Placed(arc)))),
            };
    }

    public sealed record Conic(Func<ArchFrame, IO<NurbsCurve>> Drawn) : Intrados {
        public override IO<Curve> Soffit(ArchFrame frame) => Drawn(frame).Map(static Curve (drawn) => drawn);

        public override IO<Curve> Extrados(Tolerances tolerances, ArchFrame frame, double height)
            => (from whole in use(Drawn(frame))
                from half in use(Products.Of(() => whole.Trim(whole.Domain.T0, whole.Domain.Mid)))
                from pieces in Products.Acquired(Products.Many(() => half.Offset(frame.At(new(-1d, 1d)), frame.Plane.Normal, height, tolerances.Absolute, CurveOffsetCornerStyle.None)))
                from left in use(CurveConstruction.Joined(tolerances, pieces, preserveDirection: true))
                from right in use(Edits.Transformed(left, Transform.Mirror(frame.Plane.Origin, frame.Plane.XAxis)))
                from reversed in Products.Accepted(right.Reverse)
                from line in ArchGeometry.Chained(line => line.Append(left) && line.Append(right))
                select line).Bracket();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ArchGeometry {

    // --- [FORMS]

    public static IO<Brep> Body(Tolerances tolerances, ArchState arch) {
        Intrados intrados = arch.Intrados(tolerances);
        ArchFrame frame = arch.Frame;
        Seq<double> apex = int.IsEvenInteger(arch.Body.Voussoirs) ? Seq(0.5) : [];
        return (from beds in use(intrados.Bedding(frame)).Bind(line => IO.lift(Beds(arch.Body, frame, line)))
                from soffits in Pieces(tolerances, intrados.Soffit(frame), beds, apex, 0d)
                from backs in Pieces(tolerances, intrados.Extrados(tolerances, frame, arch.Body.Ring), beds, apex, arch.Body.Ring)
                from raised in arch.Body.CrownRing.Traverse(height => Pieces(tolerances, intrados.Extrados(tolerances, frame, height), beds.Last.ToSeq(), [], height)
                    .Map(static pieces => pieces[pieces.Count / 2])).As()
                from outlines in Products.Acquired(Products.Each(soffits.Zip(backs).Map((pair, at) => Voussoir(pair.First, raised.Filter(_ => at == arch.Body.Voussoirs / 2).IfNone(pair.Second)))))
                from extrusions in Products.Acquired(Products.Many(() => outlines.Map(outline => Extrusion.Create(outline, arch.Span.Frame, arch.Body.Depth, cap: true))))
                from stones in Products.Acquired(Products.Many(() => extrusions.Map(static extrusion => extrusion.ToBrep(splitKinkyFaces: true))))
                from body in Products.Copied(stones[0], whole => stones.Tail.Iter(whole.Append))
                select body).Bracket();
    }

    // --- [LINES]

    public static IO<Curve> Chained(Func<PolyCurve, bool> appended)
        => (from line in use(static () => new PolyCurve())
            from accepted in Products.Accepted(() => appended(line))
            from flat in IO.lift(line.RemoveNesting)
            from valid in Products.Of<Curve>(() => line)
            select valid).BracketFail();

    private static IO<Curve> Voussoir(Curve soffit, Curve back)
        => Products.Accepted(back.Reverse) >> Chained(line => line.Append(soffit) && line.Append(new Line(soffit.PointAtEnd, back.PointAtStart))
            && line.Append(back) && line.Append(new Line(back.PointAtEnd, soffit.PointAtStart)));

    // --- [BEDS]

    private static Fin<Seq<Line>> Beds(ArchBody body, ArchFrame frame, Curve line) {
        (int sides, int central) = int.DivRem(body.Voussoirs, 2);
        double whole = (2d * sides) + (central * body.Keystone.Map(static keystone => keystone.Width).IfNone(1d));
        return Conversions.Required(line.NormalizedLengthParameters([.. Enumerable.Range(0, sides + central).Select(bed => bed / whole)], 0d))
            .Map(parameters => toSeq(parameters).Tail.Map(t => new Line(line.PointAt(t), Vector3d.CrossProduct(frame.Plane.Normal, line.TangentAt(t)), 1d)).Strict());
    }

    private static IO<Seq<Curve>> Pieces(Tolerances tolerances, IO<Curve> drawn, Seq<Line> beds, Seq<double> apex, double height)
        => from line in use(drawn)
           let domain = line.Domain
           from crossings in Products.Each(beds.Map((bed, at) => Crossing(tolerances, line, domain.Mid, bed, height, at)))
           let left = domain.T0.Cons(crossings)
           let cuts = left + apex.Map(domain.ParameterAt) + left.Rev().Map(t => domain.T0 + domain.T1 - t)
           from pieces in Products.Acquired(Products.Many(() => cuts.Zip(cuts.Tail, line.Trim)))
           select pieces;

    private static IO<double> Crossing(Tolerances tolerances, Curve line, double crown, Line bed, double height, int at)
        => from events in CurveCrossings.Of(() => Intersection.CurveLine(line, bed, tolerances.Absolute, tolerances.Absolute))
           let back = bed.PointAtLength(height)
           from crossing in IO.lift(events.Filter(crossing => crossing.ParameterA <= crown).OrderBy(crossing => (crossing.PointA - back).SquareLength)
               .Select(Some).FirstOrDefault().ToFin(Fault.Of(ArchReason.BedOutside, bed, at)))
           select crossing.ParameterA;
}
