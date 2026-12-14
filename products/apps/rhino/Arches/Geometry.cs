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

    public Plane Frame => Framed(Start, End, Normal);

    public Plane Facing(double rise) => Framed(Start, End, double.CopySign(1d, rise) * Normal);

    public static Fin<ArchSpan> Validated(Point3d start, Point3d end, Vector3d normal)
        => TryCreate(start, end, normal, out ArchSpan? span, out Fault<ArchReason>? fault) ? span : fault;

    public double Rise(Point3d cursor) => (cursor - Baseline.PointAt(0.5)) * Frame.YAxis;

    static partial void ValidateFactoryArguments(ref Fault<ArchReason>? validationError, ref Point3d start, ref Point3d end, ref Vector3d normal) {
        Plane frame = Framed(start, end, normal);
        validationError = frame.IsValid ? null : Fault.Of(ArchReason.Degenerate, (start, end, normal));
        normal = frame.ZAxis;
    }

    private static Plane Framed(Point3d start, Point3d end, Vector3d normal)
        => new(new Line(start, end).PointAt(0.5), end - start, Vector3d.CrossProduct(normal, end - start));
}

internal sealed record ArchFrame(Plane Plane, double Length) {
    public Transform Mirror => Transform.Mirror(Plane.Origin, Plane.XAxis);

    public Point3d At(System.Numerics.Complex at) => Plane.PointAt(at.Real * Length, at.Imaginary * Length);

    public Arc Placed(ArchArc arc) => new(At(arc.Start), At(arc.Middle), At(arc.End));
}

internal sealed record ArchRing(Curve Soffit, Curve Enclosure, Curve Extrados, Option<(double Height, Curve Extrados)> Crown);

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
internal abstract partial record Intrados {
    public abstract IO<Curve> Whole(ArchFrame frame);

    public abstract IO<ArchRing> Ring(Tolerances tolerances, ArchFrame frame, ArchBody body);

    public abstract Fin<Unit> Fits(double length, ArchBody body);

    public sealed record Struck(Seq<ArchArc> Arcs, Seq<ArchArc> Enclosure) : Intrados {
        public override IO<Curve> Whole(ArchFrame frame) => Line(frame, Arcs);

        public override IO<ArchRing> Ring(Tolerances tolerances, ArchFrame frame, ArchBody body)
            => from offsets in IO.lift(Offsets(frame.Length, body))
               from soffit in use(Line(frame, Arcs))
               from enclosure in use(Line(frame, Enclosure))
               from extrados in use(Line(frame, offsets.Extrados))
               from crown in offsets.Crown.Traverse(raised => use(Line(frame, raised.Extrados)).Map(line => (raised.Height, line))).As()
               select new ArchRing(soffit, enclosure, extrados, crown);

        public override Fin<Unit> Fits(double length, ArchBody body) => Offsets(length, body).Map(static _ => unit);

        private Fin<(Seq<ArchArc> Extrados, Option<(double Height, Seq<ArchArc> Extrados)> Crown)> Offsets(double length, ArchBody body)
            => from extrados in ArchArc.Offset(Enclosure, body.Ring / length)
               from crown in body.CrownRing.Traverse(height => ArchArc.Offset(Enclosure, height / length).Map(line => (height, line))).As()
               select (extrados, crown);

        private static IO<Curve> Line(ArchFrame frame, Seq<ArchArc> half)
            => ArchArc.Merged(half + half.Rev().Map(static arc => arc.Mirrored)) switch {
                [var only] => Products.Of<Curve>(() => new ArcCurve(frame.Placed(only))),
                var arcs => ArchGeometry.Chained(arcs.Map<Func<PolyCurve, bool>>(arc => line => line.Append(frame.Placed(arc)))),
            };
    }

    public sealed record Conic(Func<ArchFrame, IO<NurbsCurve>> Drawn) : Intrados {
        public override IO<Curve> Whole(ArchFrame frame) => Drawn(frame).Map(static Curve (drawn) => drawn);

        public override IO<ArchRing> Ring(Tolerances tolerances, ArchFrame frame, ArchBody body)
            => from whole in use(Drawn(frame))
               from half in use(Products.Of(() => whole.Trim(whole.Domain.T0, whole.Domain.Mid)))
               from extrados in Offset(tolerances, frame, half, body.Ring)
               from crown in body.CrownRing.Traverse(height => Offset(tolerances, frame, half, height).Map(line => (height, line))).As()
               select new ArchRing(whole, whole, extrados, crown);

        public override Fin<Unit> Fits(double length, ArchBody body) => unit;

        private static IO<Curve> Offset(Tolerances tolerances, ArchFrame frame, Curve half, double height)
            => from pieces in Products.Acquired(Products.Many(() => half.Offset(frame.At(new(-1d, 1d)), frame.Plane.Normal, height, tolerances.Absolute, CurveOffsetCornerStyle.None)))
               from left in use(CurveConstruction.Joined(tolerances, pieces, preserveDirection: true))
               from right in use(Edits.Transformed(left, frame.Mirror))
               from reversed in Products.Accepted(right.Reverse)
               from whole in use(ArchGeometry.Chained([line => line.Append(left), line => line.Append(right)]))
               select whole;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ArchGeometry {

    // --- [FORMS]

    public static IO<Brep> Body(Tolerances tolerances, ArchState arch)
        => (from ring in arch.Intrados(tolerances).Ring(tolerances, arch.Frame, arch.Body)
            let sides = arch.Body.Voussoirs / 2
            from beds in IO.lift(Beds(arch, ring.Enclosure))
            let apex = int.IsEvenInteger(arch.Body.Voussoirs) ? Seq(0.5) : []
            from soffits in Pieces(tolerances, ring.Soffit, beds, apex, 0d)
            from backs in Pieces(tolerances, ring.Extrados, beds, apex, arch.Body.Ring)
            from raised in ring.Crown.Traverse(crown => Pieces(tolerances, crown.Extrados, beds.Last.ToSeq(), [], crown.Height).Map(static pieces => pieces[pieces.Count / 2])).As()
            from outlines in Products.Each(soffits.Zip(backs).Map((pair, at) => use(Voussoir(pair.First, raised.Filter(_ => at == sides).IfNone(pair.Second)))))
            from extrusions in Products.Acquired(Products.Many(() => outlines.Map(outline => Extrusion.Create(outline, arch.Span.Frame, arch.Body.Depth, cap: true))))
            from stones in Products.Acquired(Products.Many(() => extrusions.Map(static extrusion => extrusion.ToBrep(splitKinkyFaces: true))))
            from body in Products.Copied(stones[0], whole => stones.Tail.Iter(whole.Append))
            select body).Bracket();

    // --- [LINES]

    public static IO<Curve> Chained(Seq<Func<PolyCurve, bool>> segments)
        => (from line in use(static () => new PolyCurve())
            from appended in Products.Accepted(() => segments.ForAll(segment => segment(line)))
            from flat in IO.lift(line.RemoveNesting)
            from valid in Products.Of<Curve>(() => line)
            select valid).BracketFail();

    // --- [BEDS]

    private static Fin<Seq<Line>> Beds(ArchState arch, Curve enclosure) {
        (int sides, int central) = int.DivRem(arch.Body.Voussoirs, 2);
        double whole = (2d * sides) + (central * arch.Body.Keystone.Map(static keystone => keystone.Width).IfNone(1d));
        return Conversions.Required(enclosure.NormalizedLengthParameters([.. toSeq(Range(0, sides + central)).Map(bed => bed / whole)], 0d))
            .Map(parameters => toSeq(parameters).Tail.Map(t => new Line(enclosure.PointAt(t), Vector3d.CrossProduct(arch.Frame.Plane.Normal, enclosure.TangentAt(t)), 1d)).Strict());
    }

    private static IO<Seq<Curve>> Pieces(Tolerances tolerances, Curve line, Seq<Line> beds, Seq<double> apex, double height)
        => from crossings in Products.Each(beds.Map((bed, at) => Crossing(tolerances, line, bed, height, at)))
           let domain = line.Domain
           let left = domain.T0.Cons(crossings)
           let cuts = left + apex.Map(domain.ParameterAt) + left.Rev().Map(t => domain.T0 + domain.T1 - t)
           from pieces in Products.Acquired(Products.Many(() => cuts.Zip(cuts.Tail, line.Trim)))
           select pieces;

    private static IO<double> Crossing(Tolerances tolerances, Curve line, Line bed, double height, int at)
        => CurveCrossings.Of(() => Intersection.CurveLine(line, bed, tolerances.Absolute, tolerances.Absolute))
            .Bind(events => IO.lift(toSeq(events.Map(static crossing => crossing.ParameterA).Filter(t => t <= line.Domain.Mid)
                .OrderBy(t => line.PointAt(t).DistanceToSquared(bed.PointAtLength(height)))).Head.ToFin(Fault.Of(ArchReason.BedOutside, bed, at))));

    // --- [STONES]

    private static IO<Curve> Voussoir(Curve soffit, Curve back)
        => Products.Accepted(back.Reverse).Bind(_ => Chained([
            line => line.Append(soffit),
            line => line.Append(new Line(soffit.PointAtEnd, back.PointAtStart)),
            line => line.Append(back),
            line => line.Append(new Line(back.PointAtEnd, soffit.PointAtStart)),
        ]));
}
