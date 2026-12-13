using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Solids;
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

    public static Fin<ArchSpan> Validated(Point3d start, Point3d end, Vector3d normal)
        => TryCreate(start, end, normal, out ArchSpan? span, out Fault<ArchReason>? fault) ? span : fault;

    public double Rise(Point3d cursor) => Frame switch { var frame => (cursor - frame.Origin) * frame.YAxis };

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
}

internal sealed record Haunch(Curve Soffit, Curve Enclosure, Curve Extrados, Option<(double Ring, Curve Extrados)> Crown);

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
internal abstract partial record Intrados {
    public abstract IO<Curve> Whole(Tolerances tolerances, ArchFrame frame);

    public abstract IO<Haunch> Haunch(Tolerances tolerances, ArchFrame frame, ArchBody body);

    public abstract Fin<Unit> Fits(double length, ArchBody body);

    public sealed record Struck(Seq<ArchArc> Arcs, Seq<ArchArc> Enclosure) : Intrados {
        public override IO<Curve> Whole(Tolerances tolerances, ArchFrame frame)
            => Line(tolerances, frame, ArchArc.Merged(Arcs + Arcs.Rev().Map(static arc => new ArchArc(ArchArc.Mirror(arc.Center), ArchArc.Mirror(arc.End), arc.Sweep))));

        public override IO<Haunch> Haunch(Tolerances tolerances, ArchFrame frame, ArchBody body)
            => from offsets in IO.lift(Offsets(frame.Length, body))
               from soffit in Line(tolerances, frame, Arcs)
               from enclosure in Line(tolerances, frame, Enclosure)
               from extrados in Line(tolerances, frame, offsets.Extrados)
               from crown in offsets.Crown.Traverse(raised => Line(tolerances, frame, raised.Extrados).Map(curve => (raised.Ring, curve))).As()
               select new Haunch(soffit, enclosure, extrados, crown);

        public override Fin<Unit> Fits(double length, ArchBody body) => Offsets(length, body).Map(static _ => unit);

        private Fin<(Seq<ArchArc> Extrados, Option<(double Ring, Seq<ArchArc> Extrados)> Crown)> Offsets(double length, ArchBody body)
            => from extrados in ArchArc.Offset(Enclosure, body.Ring / length)
               from crown in body.CrownRing.Traverse(ring => ArchArc.Offset(Enclosure, ring / length).Map(line => (ring, line))).As()
               select (extrados, crown);

        private static IO<Curve> Line(Tolerances tolerances, ArchFrame frame, Seq<ArchArc> arcs)
            => Products.Acquired(Products.Many(() => arcs.Map(arc => double.Sign(arc.Sweep) switch {
                var turn => (turn * (arc.Start - arc.Center).Phase) switch {
                    var angle => (Curve)new ArcCurve(new Arc(
                        new Circle(new Plane(frame.At(arc.Center), frame.Plane.XAxis, turn * frame.Plane.YAxis), arc.Radius * frame.Length),
                        new Interval(angle, angle + double.Abs(arc.Sweep)))),
                },
            }))).Bind(segments => CurveConstruction.Joined(tolerances, segments, preserveDirection: true)).Bracket();
    }

    public sealed record Conic(Func<ArchFrame, IO<NurbsCurve>> Drawn) : Intrados {
        public override IO<Curve> Whole(Tolerances tolerances, ArchFrame frame) => Drawn(frame).Map(static Curve (drawn) => drawn);

        public override IO<Haunch> Haunch(Tolerances tolerances, ArchFrame frame, ArchBody body)
            => from whole in Drawn(frame)
               from half in Products.Of(() => whole.Trim(whole.Domain.T0, whole.Domain.Mid))
               from extrados in Offset(tolerances, frame, half, body.Ring)
               from crown in body.CrownRing.Traverse(ring => Offset(tolerances, frame, half, ring).Map(curve => (ring, curve))).As()
               select new Haunch(half, half, extrados, crown);

        public override Fin<Unit> Fits(double length, ArchBody body) => unit;

        private static IO<Curve> Offset(Tolerances tolerances, ArchFrame frame, Curve half, double ring)
            => Products.Acquired(Products.Many(() => half.Offset(frame.At(new(-1d, 1d)), frame.Plane.Normal, ring, tolerances.Absolute, CurveOffsetCornerStyle.None)))
                .Bind(pieces => CurveConstruction.Joined(tolerances, pieces, preserveDirection: true)).Bracket();
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

[SmartEnum]
internal sealed partial class ArchReason : IFaultReason {
    public static readonly ArchReason Degenerate = new("span of zero length or along its normal");
    public static readonly ArchReason RiseOutside = new("rise out of range");
    public static readonly ArchReason CrownOutside = new("crown not offered by the type");
    public static readonly ArchReason LobesOutside = new("lobe count not offered by the type");
    public static readonly ArchReason RingOutside = new("ring thickness at or below zero");
    public static readonly ArchReason RingThick = new("ring thicker than an arc radius");
    public static readonly ArchReason DepthOutside = new("depth zero or infinite");
    public static readonly ArchReason VoussoirsOutside = new("voussoir count below one");
    public static readonly ArchReason KeystoneOutside = new("keystone width at or below zero or projection below zero");
    public static readonly ArchReason BedOutside = new("bed joint crossing no ring curve");

    public string Message { get; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ArchGeometry {

    // --- [FORMS]

    public static IO<Brep> Body(Tolerances tolerances, ArchState arch)
        => from haunch in arch.Intrados(tolerances).Haunch(tolerances, arch.Frame, arch.Body)
           from beds in IO.lift(Beds(arch, haunch.Enclosure))
           from soffits in Pieces(tolerances, haunch.Soffit, beds, 0d)
           from backs in Pieces(tolerances, haunch.Extrados, beds, arch.Body.Ring)
           from raised in haunch.Crown.Traverse(crown => Pieces(tolerances, crown.Extrados, beds, crown.Ring)).As()
           let sides = arch.Body.Voussoirs / 2
           from left in Products.Each(soffits.Zip(backs).Take(sides).Map(pair => Voussoir(tolerances, pair.First, pair.Second)))
           from right in Products.Each(left.Map(outline => Mirrored(arch.Frame.Plane, outline)))
           from crown in Products.Each(soffits.Zip(raised.IfNone(backs)).Skip(sides).Map(pair => CrownVoussoir(tolerances, arch.Frame.Plane, pair.First, pair.Second)))
           from stones in Products.Each((left + crown + right.Rev()).Map(outline =>
               SolidAssembly.ProfiledExtrusion(arch.Span.Frame, arch.Body.Depth, outline, [], cap: true).Bind(static extruded => Products.Of(() => extruded.ToBrep(splitKinkyFaces: true)))))
           from body in Products.Of(() => stones.Tail.Fold(stones[0], static (whole, stone) => {
               whole.Append(stone);
               return whole;
           }))
           select body;

    // --- [LINES]

    private static IO<Curve> Mirrored(Plane plane, Curve curve) => Edits.Transformed(curve, Transform.Mirror(plane.Origin, plane.XAxis));

    // --- [BEDS]

    private static Fin<Seq<Line>> Beds(ArchState arch, Curve enclosure) {
        (int sides, int central) = int.DivRem(arch.Body.Voussoirs, 2);
        double half = sides + (central * arch.Body.Keystone.Map(static keystone => keystone.Width).IfNone(1d) / 2d);
        return Products.Each(toSeq(Range(1, sides + central - 1)), (bed, _) =>
            CurveEvaluation.Resolve(enclosure, new CurveAddress.Along(CurveMeasure.NormalizedLength, bed / half))
                .Map(t => new Line(enclosure.PointAt(t), Vector3d.CrossProduct(arch.Frame.Plane.Normal, enclosure.TangentAt(t)), 1d)));
    }

    private static IO<Seq<Curve>> Pieces(Tolerances tolerances, Curve curve, Seq<Line> beds, double distance)
        => from crossings in Products.Each(beds.Map((bed, at) => Crossing(tolerances, curve, bed, distance, at)))
           let cuts = curve.Domain.T0.Cons(crossings).Add(curve.Domain.T1)
           from pieces in Products.Many(() => cuts.Zip(cuts.Tail, (start, end) => curve.Trim(new Interval(start, end))))
           select pieces;

    private static IO<double> Crossing(Tolerances tolerances, Curve curve, Line bed, double distance, int at)
        => from events in CurveCrossings.Of(() => Intersection.CurveLine(curve, bed, tolerances.Absolute, tolerances.Absolute))
           from nearest in IO.lift(toSeq(events.OrderBy(crossing => crossing.PointA.DistanceTo(bed.PointAtLength(distance)))).Head.ToFin(Fault.Of(ArchReason.BedOutside, bed, at)))
           select nearest.ParameterA;

    // --- [STONES]

    private static IO<Curve> Voussoir(Tolerances tolerances, Curve soffit, Curve back)
        => (from startBed in use(Bed(soffit.PointAtStart, back.PointAtStart))
            from endBed in use(Bed(soffit.PointAtEnd, back.PointAtEnd))
            from outline in CurveConstruction.Joined(tolerances, Seq(soffit, back, startBed, endBed), preserveDirection: false)
            select outline).Bracket();

    private static IO<Curve> CrownVoussoir(Tolerances tolerances, Plane plane, Curve soffit, Curve back)
        => (from bed in use(Bed(soffit.PointAtStart, back.PointAtStart))
            from mirrored in Products.Acquired(Products.Each(Seq(soffit, back, bed).Map(curve => Mirrored(plane, curve))))
            from outline in CurveConstruction.Joined(tolerances, Seq(soffit, back, bed) + mirrored, preserveDirection: false)
            select outline).Bracket();

    private static IO<Curve> Bed(Point3d soffit, Point3d back) => Products.Of<Curve>(() => new LineCurve(soffit, back));
}
