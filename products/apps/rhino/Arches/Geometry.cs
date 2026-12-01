using Rasm.Rhino;
using Rasm.Rhino.Document.Units;
using Rasm.Rhino.Modeling;
using Rasm.Rhino.Modeling.Curves;
using Rasm.Rhino.Modeling.Intersections;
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

    public static Fin<ArchSpan> Validated(Point3d start, Point3d end, Vector3d normal) =>
        TryCreate(start, end, normal, out ArchSpan? span, out Fault<ArchReason>? fault) ? span : fault;

    public double Rise(Point3d cursor) => Frame switch { var frame => (cursor - frame.Origin) * frame.YAxis };

    static partial void ValidateFactoryArguments(ref Fault<ArchReason>? validationError, ref Point3d start, ref Point3d end, ref Vector3d normal) {
        Plane frame = Framed(start, end, normal);
        validationError = frame.IsValid ? null : Fault.Of(ArchReason.Planeless, (start, end, normal));
        normal = frame.ZAxis;
    }

    private static Plane Framed(Point3d start, Point3d end, Vector3d normal) =>
        new(new Line(start, end).PointAt(0.5), end - start, Vector3d.CrossProduct(normal, end - start));
}

internal sealed record ArchFrame(Plane Plane, double Length) {
    public Point3d At(System.Numerics.Complex at) => Plane.PointAt(at.Real * Length, at.Imaginary * Length);

    public Curve Drawn(ArchArc arc) {
        int turn = double.Sign(arc.Sweep);
        double angle = turn * (arc.Start - arc.Center).Phase;
        return new ArcCurve(new Arc(new Circle(new Plane(At(arc.Center), Plane.XAxis, turn * Plane.YAxis), arc.Radius * Length), new Interval(angle, angle + double.Abs(arc.Sweep))));
    }
}

internal sealed record Haunch(Curve Soffit, Curve Enclosure, Seq<Curve> Extrados);

[Union(ConversionFromValue = ConversionOperatorsGeneration.None, SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
internal abstract partial record Intrados {
    public abstract IO<Curve> Whole(Tolerances tolerances, ArchFrame frame);

    public abstract IO<Haunch> Haunch(Tolerances tolerances, ArchFrame frame, Seq<double> rings);

    public sealed record Struck(Seq<ArchArc> Arcs, Seq<ArchArc> Enclosure) : Intrados {
        public override IO<Curve> Whole(Tolerances tolerances, ArchFrame frame) =>
            Line(tolerances, frame, ArchArc.Merged(Arcs + Arcs.Rev().Map(static arc => new ArchArc(ArchArc.Mirror(arc.Center), ArchArc.Mirror(arc.End), arc.Sweep))));

        public override IO<Haunch> Haunch(Tolerances tolerances, ArchFrame frame, Seq<double> rings) =>
            from soffit in Line(tolerances, frame, Arcs)
            from enclosure in Line(tolerances, frame, Enclosure)
            from lines in IO.lift(() => Products.Each(rings, (ring, _) => ArchArc.Offset(Enclosure, ring / frame.Length)))
            from extrados in Products.Each(lines.Map(line => Line(tolerances, frame, line)))
            select new Haunch(soffit, enclosure, extrados);

        private static IO<Curve> Line(Tolerances tolerances, ArchFrame frame, Seq<ArchArc> arcs) =>
            from segments in Products.Many(() => arcs.Map(frame.Drawn))
            from line in ArchGeometry.Joined(tolerances, segments, preserveDirection: true)
            select line;
    }

    public sealed record Conic(Func<ArchFrame, IO<NurbsCurve>> Drawn) : Intrados {
        public override IO<Curve> Whole(Tolerances tolerances, ArchFrame frame) => Drawn(frame).Map(static Curve (drawn) => drawn);

        public override IO<Haunch> Haunch(Tolerances tolerances, ArchFrame frame, Seq<double> rings) =>
            from whole in Drawn(frame)
            from half in Products.Of(() => whole.Trim(whole.Domain.T0, whole.Domain.Mid))
            from extrados in Products.Each(rings.Map(ring => Offset(tolerances, frame, half, ring)))
            select new Haunch(half, half, extrados);

        private static IO<Curve> Offset(Tolerances tolerances, ArchFrame frame, Curve half, double ring) =>
            from pieces in Products.Many(() => half.Offset(frame.At(new(-1d, 1d)), frame.Plane.Normal, ring, tolerances.Absolute, CurveOffsetCornerStyle.None))
            from line in ArchGeometry.Joined(tolerances, pieces, preserveDirection: true)
            select line;
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

[SmartEnum]
internal sealed partial class ArchReason : IFaultReason {
    public static readonly ArchReason Planeless = new("baseline and normal spanning no plane");
    public static readonly ArchReason RiseOutside = new("rise outside the span's range");
    public static readonly ArchReason CrownOutside = new("crown outside the arch's set");
    public static readonly ArchReason LobesOutside = new("lobe count outside the arch's set");
    public static readonly ArchReason RingOutside = new("ring thickness at or below zero");
    public static readonly ArchReason RingThick = new("ring thicker than the arcs it follows");
    public static readonly ArchReason DepthOutside = new("depth of zero or infinity");
    public static readonly ArchReason VoussoirsOutside = new("voussoir count below one");
    public static readonly ArchReason KeystoneOutside = new("keystone width at or below zero or projection below zero");
    public static readonly ArchReason BedOutside = new("bed joint crossing no line of the ring");

    public string Message { get; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ArchGeometry {

    // --- [FORMS]

    public static IO<Curve> Profile(Tolerances tolerances, ArchState arch) => arch.Intrados(tolerances).Whole(tolerances, arch.Frame);

    public static IO<Brep> Body(Tolerances tolerances, ArchState arch) =>
        from rings in IO.pure(Seq(arch.Body.Ring, arch.Body.Ring + arch.Body.Keystone.Map(static keystone => keystone.Projection).IfNone(0d)))
        from haunch in arch.Intrados(tolerances).Haunch(tolerances, arch.Frame, rings)
        from beds in IO.lift(() => Beds(arch, haunch.Enclosure))
        from soffits in Pieces(tolerances, haunch.Soffit, beds, 0d)
        from backs in Products.Each(haunch.Extrados.Zip(rings).Map(line => Pieces(tolerances, line.First, beds, line.Second)))
        let sides = arch.Body.Voussoirs / 2
        from left in Products.Each(soffits.Zip(backs[0]).Take(sides).Map(pair => Voussoir(tolerances, pair.First, pair.Second)))
        from right in Products.Each(left.Map(outline => Mirrored(arch.Frame.Plane, outline)))
        from crown in Products.Each(soffits.Zip(backs[1]).Skip(sides).Map(pair => CrownVoussoir(tolerances, arch.Frame.Plane, pair.First, pair.Second)))
        from stones in Products.Each((left + crown + right.Rev()).Map(outline => Stone(arch, outline)))
        from body in Products.Of(() => Gathered(stones))
        select body;

    // --- [LINES]

    public static IO<Curve> Joined(Tolerances tolerances, Seq<Curve> pieces, bool preserveDirection) =>
        from joined in Products.Many(() => Curve.JoinCurves(pieces, tolerances.Absolute, preserveDirection))
        from single in IO.lift(Fault.Unless(joined.Count is 1, RhinoReason.Declined, joined.Count).Map(_ => joined[0]))
        select single;

    private static IO<Curve> Mirrored(Plane plane, Curve curve) =>
        from copy in Products.Copied(curve)
        from moved in Transformations.Transformed(copy, Transform.Mirror(plane.Origin, plane.XAxis))
        select moved;

    // --- [BEDS]

    private static Fin<Seq<Line>> Beds(ArchState arch, Curve enclosure) {
        (int sides, int central) = int.DivRem(arch.Body.Voussoirs, 2);
        double half = sides + (central * arch.Body.Keystone.Map(static keystone => keystone.Width).IfNone(1d) / 2d);
        return Products.Each(toSeq(Range(1, sides + central - 1)), (bed, _) =>
            CurveEvaluation.Resolve(enclosure, new CurveAddress.Along(CurveMeasure.NormalizedLength, bed / half))
                .Map(t => new Line(enclosure.PointAt(t), Vector3d.CrossProduct(arch.Frame.Plane.Normal, enclosure.TangentAt(t)), 1d)));
    }

    private static IO<Seq<Curve>> Pieces(Tolerances tolerances, Curve curve, Seq<Line> beds, double distance) =>
        from crossings in Products.Each(beds.Map((bed, at) => Crossing(tolerances, curve, bed, distance, at)))
        let cuts = curve.Domain.T0.Cons(crossings).Add(curve.Domain.T1)
        from pieces in Products.Many(() => cuts.Zip(cuts.Tail, (start, end) => curve.Trim(new Interval(start, end))))
        select pieces;

    private static IO<double> Crossing(Tolerances tolerances, Curve curve, Line bed, double distance, int at) =>
        from events in CurveCrossings.Of(() => Intersection.CurveLine(curve, bed, tolerances.Absolute, tolerances.Absolute))
        from nearest in IO.lift(toSeq(events.OrderBy(crossing => crossing.PointA.DistanceTo(bed.PointAtLength(distance)))).Head.ToFin(Fault.Of(ArchReason.BedOutside, bed, at)))
        select nearest.ParameterA;

    // --- [STONES]

    private static IO<Curve> Voussoir(Tolerances tolerances, Curve soffit, Curve back) =>
        from lower in Bed(soffit.PointAtStart, back.PointAtStart)
        from upper in Bed(soffit.PointAtEnd, back.PointAtEnd)
        from outline in Joined(tolerances, Seq(soffit, back, lower, upper), preserveDirection: false)
        select outline;

    private static IO<Curve> CrownVoussoir(Tolerances tolerances, Plane plane, Curve soffit, Curve back) =>
        from bed in Bed(soffit.PointAtStart, back.PointAtStart)
        from mirrored in Products.Each(Seq(soffit, back, bed).Map(curve => Mirrored(plane, curve)))
        from outline in Joined(tolerances, Seq(soffit, back, bed) + mirrored, preserveDirection: false)
        select outline;

    private static IO<Curve> Bed(Point3d soffit, Point3d back) => Products.Of<Curve>(() => new LineCurve(soffit, back));

    private static IO<Brep> Stone(ArchState arch, Curve outline) =>
        from extruded in Products.Of(() => Extrusion.Create(outline, arch.Span.Frame, arch.Body.Depth, cap: true))
        from stone in Products.Of(() => extruded.ToBrep(splitKinkyFaces: true))
        select stone;

    private static Brep Gathered(Seq<Brep> stones) =>
        stones.Tail.Fold(stones[0], static (body, stone) => {
            body.Append(stone);
            return body;
        });
}
