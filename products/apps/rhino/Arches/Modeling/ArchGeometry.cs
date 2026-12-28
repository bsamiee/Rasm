using System.Numerics;
using Rasm.Geometry.Curves;
using Rasm.Geometry.Splines;
using Rasm.Masonry;
using Rasm.Masonry.Arches;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Modeling.Planar;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.Modeling.Surfaces;

namespace Arches.Modeling;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ArchGeometry {

    // --- [PARTS]

    public static IO<GeometryBase> Run(Conditions conditions, Arch arch)
        => Scopes.Acquired(Parts(conditions, arch).Map(static parts => new Shapes<GeometryBase>(parts))).Bind(static made => made.Only).Bracket();

    internal static IO<Seq<GeometryBase>> Parts(Conditions conditions, Arch arch)
        => arch.Ring.IsSome
            ? Scopes.Acquired(Stones(conditions, arch))
                .Bind(stones => new BrepCombination.Appended().Single(conditions, stones.Values))
                .Map(static solid => Seq<GeometryBase>(solid)).Bracket()
            : Bays(conditions, arch, bay => SoffitOf(conditions, bay).Map(static curve => Seq(curve)))
                .Map(static outlines => outlines.Geometry);

    private static IO<Curve> SoffitOf(Conditions conditions, Arch arch) {
        IO<Curve> profile = Soffit(conditions, arch);
        return arch.Stilt > 0d
            ? Scopes.Acquired(profile).Bind(curve =>
                new CurveCombination.Chained { From = arch.Span.Start, To = arch.Span.End, PreserveDirection = true }.Single(conditions, [curve])).Bracket()
            : profile;
    }

    private static IO<Curve> Soffit(Conditions conditions, Arch arch) {
        (Rhino.Geometry.Plane frame, double span) = (arch.Facing, arch.Length);
        Point3d At(Complex at) => frame.PointAt(at.Real * span, at.Imaginary * span);
        return arch.Shape.Profile.Line switch {
            ProfileLine.Struck struck => struck.Whole.Match(
                Some: whole => new CurveForm.Placed(whole) { Scale = span }.Single(conditions, frame),
                None: () => (from near in Scopes.Acquired(new CurveForm.Placed(struck.Half) { Scale = span }.Single(conditions, frame))
                             from opposite in IO.lift(struck.Half.Mirrored(Complex.Zero, Complex.ImaginaryOne))
                             from far in Scopes.Acquired(new CurveForm.Placed(opposite.Reversed()) { Scale = span }.Single(conditions, frame))
                             from crown in Scopes.Acquired(Calls.Of<Curve>(() => new LineCurve(near.PointAtEnd, far.PointAtStart)))
                             from joined in new CurveCombination.Joined { PreserveDirection = true }.Single(conditions, [near, crown, far])
                             select joined).Bracket()),
            ProfileLine.Level => Calls.Of<Curve>(() => new LineCurve(At(ArchProfile.Foot), At(-ArchProfile.Foot))),
            ProfileLine.Camber { Rise: var rise } => IO.lift(RationalQuadratic.Validated(
                    new(ArchProfile.Foot.Real * span, 0d, 0d), new(0d, 2d * rise / (1d - 4d * rise * rise) * span, 0d), new(-ArchProfile.Foot.Real * span, 0d, 0d),
                    (1d - 4d * rise * rise) / (1d + 4d * rise * rise)))
                .Bind(segment => new CurveForm.Placed(segment).Single(conditions, frame)),
            ProfileLine.Catenary { Rise: var rise } => new CurveFit.Catenary(frame.YAxis, new CatenaryShape.Through(At(new(0d, rise))))
                .Single(conditions, [At(ArchProfile.Foot), At(-ArchProfile.Foot)]),
            ProfileLine.Parabola { Rise: var rise } => new CurveFit.Primitive(CurvePrimitive.ParabolaFromVertex)
                .Single(conditions, [At(ArchProfile.Foot), At(new(0d, rise)), At(-ArchProfile.Foot)]),
            ProfileLine.Ellipse { Rise: var rise } => new CurveForm.EllipticArc(ArchProfile.Foot.Real * span, rise * span, new Interval(0d, double.Pi)).Single(conditions, frame),
        };
    }

    // --- [STONES]

    public static IO<Shapes<Brep>> Stones(Conditions conditions, Arch arch)
        => Bays(conditions, arch, bay => StonesOf(conditions, bay));

    private static IO<Seq<Brep>> StonesOf(Conditions conditions, Arch arch)
        => (from section in IO.lift(arch.Section.ToFin(Fault.Of(ArchReason.Line, subject: null)))
            from beds in IO.lift(Fault.Unless(section.JointsFit, section.Stones.IsEmpty ? MasonryReason.StonesThin : MasonryReason.JointsWide, section.Ring))
            from intrados in Scopes.Acquired(Soffit(conditions, arch))
            let courses = toSeq(section.Stones.Map(static (_, index) => index).GroupBy(section.Raised))
                .Map(static course => (Raised: course.Key, Stones: toSeq(course).Strict())).Strict()
            from cut in Scopes.Acquired(Scopes.Transfer(courses.Map(course => Course(conditions, arch, section, intrados, course.Raised, course.Stones)))
                .Map(static made => made.Flatten().Strict()))
            let outlines = toSeq(courses.Bind(static course => course.Stones).Zip(cut).OrderBy(static row => row.First).Select(static row => row.Second)).Strict()
            let through = new Interval(0d, arch.Ring.Map(static ring => ring.Depth).IfNone(0d))
            let blocks = outlines.Map(outline => Solid(conditions, arch, at => Placed(outline, arch.Deep(at)), through))
            let jambs = section.JambFaces(arch.Floor).Map(leg => Solid(conditions, arch, at =>
                Calls.Of<Curve>(() => new PolylineCurve(arch.At(leg).Map(arch.AtDepth(at)))), through))
            from stones in Scopes.Transfer(blocks + jambs)
            select stones).Bracket();

    private static IO<Shapes<T>> Bays<T>(Conditions conditions, Arch arch, Func<Arch, IO<Seq<T>>> pieces) where T : GeometryBase
        => IO.lift(arch.Bays).Bind(bays => bays switch {
            [] => IO.fail<Shapes<T>>(Fault.Of(ArchReason.NoArch, arch.Row.Bays)),
            [var only] => pieces(only).Map(static built => new Shapes<T>(built)),
            [var first, ..] when bays.ForAll(bay => bay.Length == first.Length) =>
                Scopes.Acquired(pieces(first)).Bind(template =>
                    new Arrayed(new FrameArray.Through(bays.Map(static bay => bay.Span.Frame)), first.Span.Frame).Run(conditions, template)).Bracket(),
            _ => Scopes.Transfer(bays.Map(pieces)).Map(static built => new Shapes<T>(built.Flatten().Strict()) {
                Sources = built.Bind(bay => bay.Map(static (_, index) => Seq(index))).Strict(),
            }),
        });

    private static IO<Seq<Curve>> Course(Conditions conditions, Arch arch, RingSection section, Curve intrados, double raised, Seq<int> stones) {
        (Option<ArcChain> arcs, Func<double, Complex> rim, double end, _) = section.Rim(raised);
        ProfileLine line = arch.Shape.Profile.Line;
        Seq<((double Inner, double Outer) Start, (double Inner, double Outer) End)> ends = stones.Map(section.StoneStations).Strict();
        Seq<(double Inner, double Outer)> stations = toSeq(ends.Bind(static pair => Seq(pair.Start, pair.End)).Distinct()).Strict();
        FrozenDictionary<(double Inner, double Outer), int> indices = stations.Index().ToFrozenDictionary(static row => row.Item, static row => row.Index);
        Seq<(int From, int To)> spans = ends.Map(pair => (indices[pair.Start], indices[pair.End])).Strict();
        Interval trim = raised > 0d ? new(ends[0].Start.Outer, ends[^1].End.Outer) : new(0d, end);
        return (from extrados in Scopes.Acquired(Extrados(conditions, arch, section, raised, trim))
                from inside in IO.lift(() => Parameters(conditions.Tolerances, intrados, stations.Map(static at => at.Inner), at => arch.At(line.At(at)),
                    Conversions.Present(line is ProfileLine.Struck or ProfileLine.Camber, new Interval(0d, 2d))))
                from outside in IO.lift(() => Parameters(conditions.Tolerances, extrados, stations.Map(static at => at.Outer), at => arch.At(rim(at)),
                    Conversions.Present(arcs.IsSome, trim)))
                let cuts = stations.Map(at => (Inner: inside[at.Inner], Outer: outside[at.Outer])).Strict()
                from outlines in new RailOutlines(cuts) { Spans = Some(spans) }.Run(conditions, (intrados, extrados))
                    .MapFail(static error => Fault.Of(ArchReason.JointMissed, subject: null, inner: error))
                select outlines.Values).Bracket();
    }

    private static Fin<FrozenDictionary<double, double>> Parameters(Tolerances tolerances, Curve rail, Seq<double> stations,
        Func<double, Point3d> point, Option<Interval> lengths) {
        Seq<double> ordered = toSeq(stations.Distinct().Order()).Strict();
        return lengths.Bind(span => Optional(rail.NormalizedLengthParameters([.. ordered.Map(at => double.Clamp(span.NormalizedParameterAt(at), 0d, 1d))],
                tolerances.Absolute, tolerances.Relative)).Filter(found => found.Length == ordered.Count)).Match(
                Some: found => toSeq(found),
                None: () => Calls.Each(ordered, (at, index) => rail.ClosestPoint(point(at), out double parameter, tolerances.Absolute)
                    ? Fin.Succ(parameter) : Fault.Of(ArchReason.JointMissed, point(at), index)))
            .Map(parameters => ordered.Zip(parameters).ToFrozenDictionary(static row => row.First, static row => row.Second));
    }

    // --- [EDGES]

    private static IO<Curve> Extrados(Conditions conditions, Arch arch, RingSection section, double raised, Interval span) {
        (Option<ArcChain> arcs, Func<double, Complex> at, double end, Seq<double> breaks) = section.Rim(raised);
        (double start, double stop) = (span.T0, span.T1);
        return section.Aim.IsSome
            ? Calls.Of<Curve>(() => new LineCurve(arch.At(at(start)), arch.At(at(stop))))
            : arcs.Match(
                Some: chain => IO.lift(start is 0d && stop == end ? chain : chain.SubChain(start / end, stop / end))
                    .Bind(trimmed => new CurveForm.Placed(trimmed) { Scale = arch.Length }.Single(conditions, arch.Facing)),
                None: () => new CurveForm.Function(along => arch.At(at(along)), span) {
                    Breaks = breaks.Filter(station => station > start && station < stop).Strict(),
                }.Single(conditions, Rhino.Geometry.Plane.WorldXY));
    }

    // --- [SOLIDS]

    private static IO<Brep> Solid(Conditions conditions, Arch arch, Func<double, IO<Curve>> face, Interval through)
        => IO.lift(() => Fault.Unless(through.Length > conditions.Tolerances.Absolute, ArchReason.DepthClosed, through))
            >> IO.lift(() => Fault.Unless(Seq(through.T0, through.T1).ForAll(depth => arch.Widened(depth) is > 0d and < double.PositiveInfinity),
                ArchReason.JambsCross, through))
            >> (arch.Ring.ForAll(static ring => ring.Square)
            ? (from outline in Scopes.Acquired(face(through.T0))
               let extrusion = through.Length * (arch.Inward * arch.Span.Frame.ZAxis)
               from extruded in Scopes.Acquired(new ProfileExtrusion(arch.Span.Frame with { Origin = arch.Span.Frame.Origin + arch.Inward * through.T0 }, extrusion)
                   .Single(conditions, [outline]))
               from solid in new BrepConversion { SplitKinkyFaces = true }.Single(conditions, extruded)
               select solid).Bracket()
            : (from faces in Scopes.Acquired(Scopes.Transfer(Seq(through.T0, through.T1).Map(face)))
               from sides in Scopes.Acquired(new Loft.Ruled().Single(conditions, faces))
               from solid in new EditSequence<Brep>(new BrepEdit.SplitKinks(), new BrepEdit.Cap()).Single(conditions, sides)
               select solid).Bracket());

    private static IO<Curve> Placed(Curve face, Transform transform) => Scopes.Transfer(face.DuplicateCurve,
        curve => Calls.Accepted(() => curve.Transform(transform)).Map(_ => curve));

    public static IO<Shapes<Brep>> Voids(Conditions conditions, Arch arch, Interval through)
        => Bays(conditions, arch, bay => Void(conditions, bay, through).Map(static shape => Seq(shape)));

    public static IO<Shapes<Brep>> Voids(Conditions conditions, Arch arch, Seq<(int Bay, Interval Depth)> through)
        => (from bays in IO.lift(arch.Bays)
            from voids in Scopes.Transfer(through.Map(cut => IO.lift(bays.At(cut.Bay).ToFin(Fault.Of(ArchReason.NoArch, cut.Bay)))
                .Bind(bay => Void(conditions, bay, cut.Depth))))
            select new Shapes<Brep>(voids)).Bracket();

    private static IO<Brep> Void(Conditions conditions, Arch arch, Interval through)
        => Scopes.Acquired(arch.Section.Match(
            Some: section => IO.lift(Fault.Unless(section.JointsFit, MasonryReason.JointsWide, section.Ring.Joint))
                .Bind(_ => Roof(conditions, arch, section)),
            None: () => Soffit(conditions, arch)))
            .Bind(roof => Solid(conditions, arch, depth => OpeningFace(conditions, arch, roof, depth), through)).Bracket();

    private static IO<Curve> OpeningFace(Conditions conditions, Arch arch, Curve roof, double depth) {
        Rhino.Geometry.Plane floor = new(arch.Span.Frame.Origin + arch.Inward * depth - arch.Up * (2d * conditions.Tolerances.Absolute), arch.Up);
        return (from head in Scopes.Acquired(Placed(roof, arch.Deep(depth)))
                from sill in Scopes.Acquired(Calls.Of<Curve>(() => new LineCurve(floor.ClosestPoint(head.PointAtEnd), floor.ClosestPoint(head.PointAtStart))))
                from face in new CurveCombination.Chained { Closed = true, PreserveDirection = true }.Single(conditions, [head, sill])
                select face).Bracket();
    }

    private static IO<Curve> Roof(Conditions conditions, Arch arch, RingSection section) {
        Seq<IO<Curve>> parts = section.RoofParts.Map(part => Extrados(conditions, arch, section, part.Raised,
            new Interval(section.RimStation(part.From, part.Raised), section.RimStation(part.To, part.Raised))));
        return parts switch {
            [var only] => only,
            _ => Scopes.Acquired(Scopes.Transfer(parts))
                .Bind(rails => new CurveCombination.Chained { PreserveDirection = true }.Single(conditions, rails)).Bracket(),
        };
    }
}
