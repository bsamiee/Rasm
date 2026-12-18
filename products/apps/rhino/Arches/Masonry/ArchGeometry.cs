using System.Numerics;
using Arches.Profiles;
using Rasm.Geometry;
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
        IO<Shapes<Curve>> profile = arch.Shape.Profile.Line.Drawn(conditions, arch.Facing, arch.Length);
        return arch.Stilt > 0d
            ? Joined(conditions, profile, curve => [new(arch.Span.Start, curve.PointAtStart), new(curve.PointAtEnd, arch.Span.End)])
            : profile.Bind(static drawn => drawn.Only);
    }

    internal static IO<Shapes<Curve>> Soffits(Conditions conditions, Arch arch)
        => Bays(conditions, arch, SoffitOf(conditions, arch).Map(static curve => Seq(curve)));

    // --- [STONES]

    public static IO<Shapes<Brep>> Stones(Conditions conditions, Arch arch)
        => Bays(conditions, arch,
            (from section in IO.lift(arch.Section.ToFin(Fault.Of(ArchReason.Line, subject: null)))
             from intrados in Scopes.Acquired(arch.Shape.Profile.Line.Drawn(conditions, arch.Facing, arch.Length)).Bind(static made => made.Only)
             let courses = toSeq(Range(0, section.Ring.Count).GroupBy(section.Raised))
                 .Map(static course => (Raised: course.Key, Stones: toSeq(course).Strict())).Strict()
             let cuts = courses.Map(course => Course(conditions, arch, section, intrados, course.Raised, course.Stones))
             from cut in Scopes.Acquired(Scopes.Transfer(cuts).Map(static made => made.Flatten().Strict()))
             let outlines = toSeq(courses.Bind(static course => course.Stones).Zip(cut).OrderBy(static row => row.First))
                 .Map(static row => row.Second).Strict()
             let depth = arch.Ring.Map(static ring => ring.Depth).IfNone(0d)
             let blocks = outlines.Map(outline => Solid(conditions, arch, at => Placed(outline.DuplicateCurve, arch.Deep(at)), 0d, depth))
             let legs = Legs(arch, section).Map(leg => Solid(conditions, arch, at =>
                 Calls.Of<Curve>(() => new PolylineCurve(arch.At(leg).Map(arch.AtDepth(at)))), 0d, depth))
             from stones in Scopes.Transfer(blocks + legs)
             select stones).Bracket());

    private static IO<Shapes<T>> Bays<T>(Conditions conditions, Arch arch, IO<Seq<T>> pieces) where T : GeometryBase
        => arch.Row is { Bays: 1, Rail.IsNone: true }
            ? pieces.Map(static stones => new Shapes<T>(stones))
            : (from bays in IO.lift(arch.Bays)
               from stones in Scopes.Acquired(pieces)
               from copies in new Arrayed(new FrameArray.Through(bays.Map(static bay => bay.Span.Frame)), arch.Span.Frame).Run(conditions, stones)
               select copies).Bracket();

    private static IO<Seq<Curve>> Course(Conditions conditions, Arch arch, RingSection section, Curve intrados, double raised, Seq<int> stones) {
        Option<(double From, double To)> span = raised > 0d
            ? Some((section.Stones[stones[0]].From, section.Stones[stones[^1]].To))
            : None;
        Seq<(Joint Start, Joint End)> ends = stones.Map(section.StoneEnds).Strict();
        Seq<Joint> joints = toSeq(ends.Bind(static pair => Seq(pair.Start, pair.End)).Distinct()).Strict();
        FrozenDictionary<Joint, int> indices = joints.Map(static (at, index) => (At: at, Index: index)).ToFrozenDictionary(static row => row.At, static row => row.Index);
        Seq<(int From, int To)> spans = ends.Map(pair => (From: indices[pair.Start], To: indices[pair.End])).Strict();
        return (from extrados in Scopes.Acquired(Extrados(conditions, arch, section, raised, span)).Bind(static made => made.Only)
                from cuts in IO.lift(() => Calls.Each(joints, (joint, index) =>
                    from inner in Parameter(conditions, intrados, arch.At(joint.Intrados), index)
                    from outer in Parameter(conditions, extrados, arch.At(joint.Extrados), index)
                    select (Inner: inner, Outer: outer)))
                from outlines in RailOutlines.AtParameters(conditions, (intrados, extrados), cuts, Some(spans))
                    .MapFail(static error => Fault.Of(ArchReason.JointMissed, subject: null, inner: error))
                select outlines.Values).Bracket();
    }

    private static Fin<double> Parameter(Conditions conditions, Curve curve, Point3d at, int index)
        => curve.ClosestPoint(at, out double parameter, conditions.Tolerances.Absolute)
            ? parameter
            : Fault.Of(ArchReason.JointMissed, at, index);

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
                   let from = row / (double)rows
                   let to = (row + 1d) / rows
                   let bottom = row is 0 ? 0d : gap
                   let innerFrom = double.Lerp(floor, 0d, from) + bottom
                   let outerFrom = double.Lerp(floor, outerTop, from) + bottom
                   let innerTo = double.Lerp(floor, 0d, to) - gap
                   let outerTo = double.Lerp(floor, outerTop, to) - gap
                   from side in Seq(1d, -1d)
                   let start = new Complex(side * Strokes.Foot.Real, innerFrom)
                   let peak = Conversions.Present(outerTo > outerFrom, new Complex(side * toe, outerTo))
                   select Seq(start, new Complex(side * Strokes.Foot.Real, innerTo)) + peak.ToSeq() + Seq(new Complex(side * toe, outerFrom), start);
        }
    }

    // --- [EDGES]

    private static IO<Shapes<Curve>> Extrados(Conditions conditions, Arch arch, RingSection section, double raised, Option<(double From, double To)> span = default) {
        (Option<ArcChain> arcs, Func<double, Complex> at, double end, Seq<double> breaks) = section.Rim(raised);
        (double start, double stop) = span.Map(range => (section.RimStation(range.From, raised), section.RimStation(range.To, raised))).IfNone((0d, end));
        return section.Aim.IsSome
            ? new CurveFit.Polygonal().Run(conditions, [arch.At(at(start)), arch.At(at(stop))])
            : arcs.Match(
                Some: chain => IO.lift(start is 0d && stop == end ? Fin.Succ(chain) : chain.SubChain(start / end, stop / end))
                    .Bind(trimmed => new CurveForm.Arcs(trimmed) { Scale = arch.Length }.Run(conditions, arch.Facing)),
                None: () => new CurveForm.Function(along => arch.At(at(along)), new Interval(start, stop)) {
                    Breaks = breaks.Filter(station => station > start && station < stop).Strict(),
                }.Run(conditions, Rhino.Geometry.Plane.WorldXY));
    }

    private static IO<Curve> Joined(Conditions conditions, IO<Shapes<Curve>> edge, Func<Curve, Seq<Line>> sides)
        => (from drawn in Scopes.Acquired(edge).Bind(static made => made.Only)
            from legs in Scopes.Acquired(Calls.Many<Curve>(() => sides(drawn).Filter(leg => leg.Length > conditions.Tolerances.Absolute)
                .Map(static leg => new LineCurve(leg)), minimum: 0))
            from joined in new CurveCombination.Joined { PreserveDirection = true }.Run(conditions, drawn.Cons(legs))
            from only in joined.Only
            select only).Bracket();

    // --- [SOLIDS]

    private static IO<Brep> Solid(Conditions conditions, Arch arch, Func<double, IO<Curve>> face, double front, double back)
        => IO.lift(() => Fault.Unless(back - front > conditions.Tolerances.Absolute, ArchReason.DepthClosed, (front, back)))
            >> IO.lift(() => Fault.Unless(Seq(front, back).ForAll(depth => arch.Widened(depth) is > 0d and < double.PositiveInfinity),
                ArchReason.JambsCross, (front, back)))
            >> (arch.Ring.ForAll(static ring => ring.Square)
            ? (from outline in Scopes.Acquired(face(front))
               let extrusion = (back - front) * (arch.Inward * arch.Span.Frame.ZAxis)
               from extruded in Scopes.Acquired(new ProfileExtrusion(arch.Span.Frame with { Origin = arch.Span.Frame.Origin + arch.Inward * front }, extrusion)
                   .Run(conditions, [outline])).Bind(static made => made.Only)
               from solid in new BrepConversion { SplitKinkyFaces = true }.Run(conditions, extruded)
               from only in solid.Only
               select only).Bracket()
            : (from faces in Scopes.Acquired(Scopes.Transfer(Seq(front, back).Map(face)))
               from sides in Scopes.Acquired(new Loft.Ruled().Run(conditions, faces)).Bind(static made => made.Only)
               from solid in new Recipe<Brep>(new BrepEdit.SplitKinks(), new BrepEdit.Cap()).Run(conditions, sides)
               from only in solid.Only
               select only).Bracket());

    private static IO<Curve> Placed(Func<Curve?> made, Transform motion) => Scopes.Transfer(made, curve => Calls.Accepted(() => curve.Transform(motion)).Map(_ => curve));

    public static IO<Shapes<Brep>> Voids(Conditions conditions, Arch arch, Interval through)
        => Bays(conditions, arch, Void(conditions, arch, through).Map(static bay => Seq(bay)));

    public static IO<Shapes<Brep>> Voids(Conditions conditions, Arch arch, Seq<(int Bay, Interval Depth)> through)
        => (from bays in IO.lift(arch.Bays)
            from voids in Scopes.Transfer(through.Map(cut => Void(conditions, bays[cut.Bay], cut.Depth)))
            select new Shapes<Brep>(voids)).Bracket();

    private static IO<Brep> Void(Conditions conditions, Arch arch, Interval through)
        => (from outline in Scopes.Acquired(arch.Section.Match(
                Some: section => Roof(conditions, arch, section),
                None: () => arch.Shape.Profile.Line.Drawn(conditions, arch.Facing, arch.Length))).Bind(static made => made.Only)
             from bay in Solid(conditions, arch, depth => OpeningFace(conditions, arch, outline, depth), through.T0, through.T1)
             select bay).Bracket();

    private static IO<Curve> OpeningFace(Conditions conditions, Arch arch, Curve roof, double depth)
        => Joined(conditions, Placed(roof.DuplicateCurve, arch.Deep(depth)).Map(curve => new Shapes<Curve>([curve])), curve => {
            Point3d floor = arch.Span.Frame.Origin + arch.Inward * depth - arch.Up * (2d * conditions.Tolerances.Absolute);
            Point3d Floor(Point3d at) => at - arch.Up * ((at - floor) * arch.Up);
            Line sill = new(Floor(curve.PointAtEnd), Floor(curve.PointAtStart));
            return [new(curve.PointAtEnd, sill.From), sill, new(sill.To, curve.PointAtStart)];
        });

    private static IO<Shapes<Curve>> Roof(Conditions conditions, Arch arch, RingSection section)
        => section.RoofParts switch {
            [_] => Extrados(conditions, arch, section, 0d),
            var parts => (from profiles in Scopes.Acquired(Scopes.Transfer(parts.Map(part =>
                              Extrados(conditions, arch, section, part.Raised, Some((part.From, part.To))).Bind(static made => made.Only))))
                          from steps in Scopes.Acquired(Calls.Many<Curve>(() => profiles.Zip(profiles.Tail)
                              .Map(static pair => new Line(pair.First.PointAtEnd, pair.Second.PointAtStart))
                              .Filter(line => line.Length > conditions.Tolerances.Absolute)
                              .Map(static line => new LineCurve(line)), minimum: 0))
                          from joined in new CurveCombination.Joined { PreserveDirection = true }.Run(conditions, profiles + steps)
                          select joined).Bracket(),
        };
}
