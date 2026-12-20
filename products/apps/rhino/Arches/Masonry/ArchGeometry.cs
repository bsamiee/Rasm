using System.Numerics;
using Arches.Profiles;
using Rasm.Geometry.Curves;
using Rasm.Geometry.Statics;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Modeling.Planar;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.Modeling.Surfaces;

namespace Arches.Masonry;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ArchGeometry {
    public static IO<GeometryBase> Run(Conditions conditions, Arch arch)
        => arch.Section.Match(
            Some: _ => Scopes.Acquired(Stones(conditions, arch))
                .Bind(stones => new BrepCombination.Appended().Run(conditions, stones.Values))
                .Bind(static whole => whole.Only).Map(static GeometryBase (solid) => solid).Bracket(),
            None: () => Soffits(conditions, arch).Bind(static made => made.Only).Map(static GeometryBase (curve) => curve));

    private static IO<Curve> SoffitOf(Conditions conditions, Arch arch) {
        IO<Curve> profile = arch.Shape.Profile.Line.Drawn(conditions, arch.Facing, arch.Length);
        return arch.Stilt > 0d
            ? Joined(conditions, profile.Map(static curve => Seq(curve)),
                curves => [new(arch.Span.Start, curves[0].PointAtStart), new(curves[0].PointAtEnd, arch.Span.End)])
            : profile;
    }

    internal static IO<Shapes<Curve>> Soffits(Conditions conditions, Arch arch)
        => Bays(conditions, arch, SoffitOf(conditions, arch).Map(static curve => Seq(curve)));

    // --- [STONES]

    public static IO<Shapes<Brep>> Stones(Conditions conditions, Arch arch)
        => Bays(conditions, arch,
            (from section in IO.lift(arch.Section.ToFin(Fault.Of(ArchReason.Line, subject: null)))
             from intrados in Scopes.Acquired(arch.Shape.Profile.Line.Drawn(conditions, arch.Facing, arch.Length))
             let courses = toSeq(Range(0, section.Ring.Count).GroupBy(section.Raised))
                 .Map(static course => (Raised: course.Key, Stones: toSeq(course).Strict())).Strict()
             from cut in Scopes.Acquired(Scopes.Transfer(courses.Map(course => Course(conditions, arch, section, intrados, course.Raised, course.Stones)))
                 .Map(static made => made.Flatten().Strict()))
             let outlines = toSeq(courses.Bind(static course => course.Stones).Zip(cut).OrderBy(static row => row.First).Select(static row => row.Second)).Strict()
             let through = new Interval(0d, arch.Ring.Map(static ring => ring.Depth).IfNone(0d))
             let blocks = outlines.Map(outline => Solid(conditions, arch, at => Placed(outline, arch.Deep(at)), through))
             let jambs = Legs(arch, section).Map(leg => Solid(conditions, arch, at =>
                 Calls.Of<Curve>(() => new PolylineCurve(arch.At(leg).Map(arch.AtDepth(at)))), through))
             from stones in Scopes.Transfer(blocks + jambs)
             select stones).Bracket());

    private static IO<Shapes<T>> Bays<T>(Conditions conditions, Arch arch, IO<Seq<T>> pieces) where T : GeometryBase
        => arch.Row is { Bays: 1, Rail.IsNone: true }
            ? pieces.Map(static stones => new Shapes<T>(stones))
            : (from bays in IO.lift(arch.Bays)
               from stones in Scopes.Acquired(pieces)
               from copies in new Arrayed(new FrameArray.Through(bays.Map(static bay => bay.Span.Frame)), arch.Span.Frame).Run(conditions, stones)
               select copies).Bracket();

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
                    Conversions.Present(line is ProfileLine.Struck, new Interval(0d, 2d))))
                from outside in IO.lift(() => Parameters(conditions.Tolerances, extrados, stations.Map(static at => at.Outer), at => arch.At(rim(at)),
                    Conversions.Present(arcs.IsSome, trim)))
                let cuts = stations.Map(at => (Inner: inside[at.Inner], Outer: outside[at.Outer])).Strict()
                from outlines in RailOutlines.AtParameters(conditions, (intrados, extrados), cuts, Some(spans))
                    .MapFail(static error => Fault.Of(ArchReason.JointMissed, subject: null, inner: error))
                select outlines.Values).Bracket();
    }

    private static Fin<FrozenDictionary<double, double>> Parameters(Tolerances tolerances, Curve rail, Seq<double> stations,
        Func<double, Point3d> point, Option<Interval> lengths) {
        Seq<double> ordered = toSeq(stations.Distinct().Order()).Strict();
        return lengths.Bind(span => Optional(rail.NormalizedLengthParameters([.. ordered.Map(at => double.Clamp(span.NormalizedParameterAt(at), 0d, 1d))],
                tolerances.Absolute, tolerances.Relative)).Filter(found => found.Length == ordered.Count)).Match<Fin<Seq<double>>>(
                Some: found => toSeq(found),
                None: () => Calls.Each(ordered, (at, index) => rail.ClosestPoint(point(at), out double parameter, tolerances.Absolute)
                    ? Fin.Succ(parameter) : Fault.Of(ArchReason.JointMissed, point(at), index)))
            .Map(parameters => ordered.Zip(parameters).ToFrozenDictionary(static row => row.First, static row => row.Second));
    }

    public static Seq<Seq<Complex>> Faces(Arch arch, RingSection section) => section.Faces + Legs(arch, section);

    private static Seq<Seq<Complex>> Legs(Arch arch, RingSection section) {
        return arch.Stilt > 0d ? Courses(-arch.Stilt / arch.Length) : [];

        Seq<Seq<Complex>> Courses(double floor) {
            double reach = double.Max(section.Ring.Foot, section.EdgeLengths(0).Outer);
            int rows = int.CreateSaturating(double.Clamp(double.Round(-floor / reach, MidpointRounding.ToEven), 1d, ArchRing.MaximumStones));
            double toe = section.JambAt(floor).Real;
            double outerTop = double.Max(floor, section.Haunch.Imaginary);
            double gap = double.Min(section.Ring.Joint / 2d, double.Min(-floor, outerTop - floor) / (3d * rows));
            return from row in toSeq(Range(0, rows))
                   let baseShare = row / (double)rows
                   let topShare = (row + 1d) / rows
                   let bottom = row is 0 ? 0d : gap
                   let innerFrom = double.Lerp(floor, 0d, baseShare) + bottom
                   let outerFrom = double.Lerp(floor, outerTop, baseShare) + bottom
                   let innerTo = double.Lerp(floor, 0d, topShare) - gap
                   let outerTo = double.Lerp(floor, outerTop, topShare) - gap
                   from side in Seq(1d, -1d)
                   let start = new Complex(side * Strokes.Foot.Real, innerFrom)
                   let peak = Conversions.Present(outerTo > outerFrom, new Complex(side * toe, outerTo))
                   select Seq(start, new Complex(side * Strokes.Foot.Real, innerTo)) + peak.ToSeq() + Seq(new Complex(side * toe, outerFrom), start);
        }
    }

    // --- [EDGES]

    private static IO<Curve> Extrados(Conditions conditions, Arch arch, RingSection section, double raised, Interval span) {
        (Option<ArcChain> arcs, Func<double, Complex> at, double end, Seq<double> breaks) = section.Rim(raised);
        (double start, double stop) = (span.T0, span.T1);
        return (section.Aim.IsSome
            ? new CurveFit.Polygonal().Run(conditions, [arch.At(at(start)), arch.At(at(stop))])
            : arcs.Match(
                Some: chain => IO.lift(start is 0d && stop == end ? chain : chain.SubChain(start / end, stop / end))
                    .Bind(trimmed => new CurveForm.Arcs(trimmed) { Scale = arch.Length }.Run(conditions, arch.Facing)),
                None: () => new CurveForm.Function(along => arch.At(at(along)), span) {
                    Breaks = breaks.Filter(station => station > start && station < stop).Strict(),
                }.Run(conditions, Rhino.Geometry.Plane.WorldXY))).Bind(static made => made.Only);
    }

    private static IO<Curve> Joined(Conditions conditions, IO<Seq<Curve>> edges, Func<Seq<Curve>, Seq<Line>> stitches)
        => (from drawn in Scopes.Acquired(edges)
            from links in Scopes.Acquired(Calls.Many<Curve>(() => stitches(drawn).Filter(line => line.Length > conditions.Tolerances.Absolute)
                .Map(static line => new LineCurve(line)), minimum: 0))
            from joined in new CurveCombination.Joined { PreserveDirection = true }.Run(conditions, drawn + links).Bind(static made => made.Only)
            select joined).Bracket();

    // --- [SOLIDS]

    private static IO<Brep> Solid(Conditions conditions, Arch arch, Func<double, IO<Curve>> face, Interval through)
        => IO.lift(() => Fault.Unless(through.Length > conditions.Tolerances.Absolute, ArchReason.DepthClosed, through))
            >> IO.lift(() => Fault.Unless(Seq(through.T0, through.T1).ForAll(depth => arch.Widened(depth) is > 0d and < double.PositiveInfinity),
                ArchReason.JambsCross, through))
            >> (arch.Ring.ForAll(static ring => ring.Square)
            ? (from outline in Scopes.Acquired(face(through.T0))
               let extrusion = through.Length * (arch.Inward * arch.Span.Frame.ZAxis)
               from extruded in Scopes.Acquired(new ProfileExtrusion(arch.Span.Frame with { Origin = arch.Span.Frame.Origin + arch.Inward * through.T0 }, extrusion)
                   .Run(conditions, [outline])).Bind(static made => made.Only)
               from solid in new BrepConversion { SplitKinkyFaces = true }.Run(conditions, extruded).Bind(static made => made.Only)
               select solid).Bracket()
            : (from faces in Scopes.Acquired(Scopes.Transfer(Seq(through.T0, through.T1).Map(face)))
               from sides in Scopes.Acquired(new Loft.Ruled().Run(conditions, faces)).Bind(static made => made.Only)
               from solid in new Recipe<Brep>(new BrepEdit.SplitKinks(), new BrepEdit.Cap()).Run(conditions, sides).Bind(static made => made.Only)
               select solid).Bracket());

    private static IO<Curve> Placed(Curve face, Transform transform) => Scopes.Transfer(face.DuplicateCurve,
        curve => Calls.Accepted(() => curve.Transform(transform)).Map(_ => curve));

    public static IO<Shapes<Brep>> Voids(Conditions conditions, Arch arch, Interval through)
        => Bays(conditions, arch, Void(conditions, arch, through).Map(static bay => Seq(bay)));

    public static IO<Shapes<Brep>> Voids(Conditions conditions, Arch arch, Seq<(int Bay, Interval Depth)> through)
        => (from bays in IO.lift(arch.Bays)
            from voids in Scopes.Transfer(through.Map(cut => Void(conditions, bays[cut.Bay], cut.Depth)))
            select new Shapes<Brep>(voids)).Bracket();

    private static IO<Brep> Void(Conditions conditions, Arch arch, Interval through)
        => Scopes.Acquired(arch.Section.Match(
            Some: section => Roof(conditions, arch, section),
            None: () => arch.Shape.Profile.Line.Drawn(conditions, arch.Facing, arch.Length)))
            .Bind(roof => Solid(conditions, arch, depth => OpeningFace(conditions, arch, roof, depth), through)).Bracket();

    private static IO<Curve> OpeningFace(Conditions conditions, Arch arch, Curve roof, double depth)
        => Joined(conditions, Placed(roof, arch.Deep(depth)).Map(static curve => Seq(curve)), curves => {
            Curve curve = curves[0];
            Point3d floor = arch.Span.Frame.Origin + arch.Inward * depth - arch.Up * (2d * conditions.Tolerances.Absolute);
            Point3d Floor(Point3d at) => at - arch.Up * ((at - floor) * arch.Up);
            Line sill = new(Floor(curve.PointAtEnd), Floor(curve.PointAtStart));
            return [new(curve.PointAtEnd, sill.From), sill, new(sill.To, curve.PointAtStart)];
        });

    private static IO<Curve> Roof(Conditions conditions, Arch arch, RingSection section) {
        Seq<IO<Curve>> parts = section.RoofParts.Map(part => Extrados(conditions, arch, section, part.Raised,
            new Interval(section.RimStation(part.From, part.Raised), section.RimStation(part.To, part.Raised))));
        return parts switch {
            [var only] => only,
            _ => Joined(conditions, Scopes.Transfer(parts), static rails => rails.Zip(rails.Tail,
                static (first, next) => new Line(first.PointAtEnd, next.PointAtStart))),
        };
    }
}
