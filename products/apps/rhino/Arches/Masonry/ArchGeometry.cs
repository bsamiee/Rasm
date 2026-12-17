using System.Numerics;
using Arches.Profiles;
using Rasm.Geometry;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Booleans;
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
            None: () => {
                IO<Shapes<Curve>> line = arch.Shape.Profile.Line.Drawn(conditions, arch.Facing, arch.Length);
                return (arch.Stilt > 0d
                    ? Joined(conditions, line, curve => [new(arch.Span.Start, curve.PointAtStart), new(curve.PointAtEnd, arch.Span.End)])
                    : line.Bind(static drawn => drawn.Only)).Map(static GeometryBase (curve) => curve);
            });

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
             let legs = Legs(arch, section).Map(leg => Solid(conditions, arch, at => Placed(() =>
                 arch.Drawn(leg.Map(p => p.Imaginary > 0d ? p : new Complex(p.Real, p.Imaginary / arch.Widened(at))).Strict()), arch.Deep(at)), 0d, depth))
             from stones in Scopes.Transfer(blocks + legs)
             select stones).Bracket());

    private static IO<Shapes<Brep>> Bays(Conditions conditions, Arch arch, IO<Seq<Brep>> pieces)
        => arch.Row is { Bays: 1, Rail.IsNone: true }
            ? pieces.Map(static stones => new Shapes<Brep>(stones))
            : (from frames in IO.lift(arch.Row.Frames(arch))
               from places in IO.lift(new FrameArray.Through(frames).Placements(conditions.Tolerances, arch.Span.Frame, new LawPlacement()))
               from stones in Scopes.Acquired(pieces)
               let stage = EditStage.Geometry<Brep>()
               from copies in Scopes.Transfer(places.Bind(place => stones.Map(stone => stage.Apply(stone, [Step.Transformed<Brep>(place.Xform)]))))
               select new Shapes<Brep>(copies)).Bracket();

    private static IO<Seq<Curve>> Course(Conditions conditions, Arch arch, RingSection section, Curve intrados, double raised, Seq<int> stones) {
        Option<(double From, double To)> span = raised > 0d
            ? Some((section.Stones[stones[0]].From, section.Stones[stones[^1]].To))
            : None;
        Seq<(Joint Start, Joint End)> ends = stones.Map(section.StoneEnds).Strict();
        Seq<Joint> joints = toSeq(ends.Bind(static pair => Seq(pair.Start, pair.End)).Distinct()).Strict();
        FrozenDictionary<Joint, int> indices = joints.Map(static (at, index) => (At: at, Index: index)).ToFrozenDictionary(static row => row.At, static row => row.Index);
        Seq<Line> cuts = joints.Map(joint => new Line(arch.At(joint.Intrados), arch.At(joint.Extrados))).Strict();
        return (from extrados in Scopes.Acquired(Extrados(conditions, arch, section, raised, span)).Bind(static made => made.Only)
                from outlines in new RailOutlines(cuts) {
                    Spans = Some(ends.Map(pair => (From: indices[pair.Start], To: indices[pair.End])).Strict()),
                }.Run(conditions, (intrados, extrados)).MapFail(static error => Fault.Of(ArchReason.JointMissed, subject: null, inner: error))
                select outlines.Values).Bracket();
    }

    public static Seq<Seq<Complex>> Faces(Arch arch, RingSection section) => toSeq(Range(0, section.Ring.Count)).Map(section.Face) + Legs(arch, section);

    private static Seq<Seq<Complex>> Legs(Arch arch, RingSection section) {
        (double floor, Complex haunch, double gap) = (-arch.Stilt / arch.Length, section.Haunch, section.Ring.Joint / 2d);
        int rows = int.Max(1, (int)double.Round(-floor / Complex.Abs(section.Outer(section.Stones[0].To) - section.Outer(0d)), MidpointRounding.ToEven));
        return (from row in arch.Stilt > 0d ? toSeq(Range(0, rows)) : []
                let low = floor * (rows - row) / rows + (row is 0 ? 0d : gap)
                let high = floor * (rows - row - 1) / rows - gap
                from side in Seq(1d, -1d)
                let corners = Seq<Complex>(new(side * Strokes.Foot.Real, low), new(side * Strokes.Foot.Real, high),
                    new(side * haunch.Real, row == rows - 1 ? haunch.Imaginary - gap : high), new(side * haunch.Real, low))
                select corners.Add(corners[0])).Strict();
    }

    // --- [EDGES]

    private static IO<Shapes<Curve>> Extrados(Conditions conditions, Arch arch, RingSection section, double raised, Option<(double From, double To)> span = default) {
        (Option<ArcChain> arcs, Func<double, Complex> at, double end, Seq<double> breaks) = section.Rim(raised);
        return section.Aim.IsSome
            ? new CurveFit.Polygonal().Run(conditions, [arch.At(at(0d)), arch.At(at(end))])
            : arcs.Match(
                Some: chain => new CurveForm.Arcs(chain) { Scale = arch.Length }.Run(conditions, arch.Facing),
                None: () => {
                    (double start, double stop) = span.Map(range => (section.RimStation(range.From, raised), section.RimStation(range.To, raised))).IfNone((0d, end));
                    return new CurveForm.Function(along => arch.At(at(along)), new Interval(start, stop)) {
                        Breaks = breaks.Filter(station => station > start && station < stop).Strict(),
                    }.Run(conditions, Rhino.Geometry.Plane.WorldXY);
                });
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
        => arch.Ring.ForAll(static ring => ring.Square)
            ? (from outline in Scopes.Acquired(face(0d))
               from extruded in Scopes.Acquired(new ProfileExtrusion(arch.Span.Frame with { Origin = arch.Span.Frame.Origin + arch.Inward * front }, front - back)
                   .Run(conditions, [outline])).Bind(static made => made.Only)
               from solid in new BrepConversion { SplitKinkyFaces = true }.Run(conditions, extruded)
               from only in solid.Only
               select only).Bracket()
            : (from faces in Scopes.Acquired(Scopes.Transfer(Seq(front, back).Map(face)))
               from sides in Scopes.Acquired(new Loft.Ruled().Run(conditions, faces)).Bind(static made => made.Only)
               from solid in new Recipe<Brep>(new BrepEdit.SplitKinks(), new BrepEdit.Cap()).Run(conditions, sides)
               from only in solid.Only
               select only).Bracket();

    private static IO<Curve> Placed(Func<Curve?> made, Transform motion) => Scopes.Transfer(made, curve => Calls.Accepted(() => curve.Transform(motion)).Map(_ => curve));

    public static IO<Shapes<Brep>> Voids(Conditions conditions, Arch arch, Interval through)
        => Bays(conditions, arch,
            (from outline in Scopes.Acquired(Joined(conditions, arch.Section.Match(
                Some: section => Extrados(conditions, arch, section, 0d),
                None: () => arch.Shape.Profile.Line.Drawn(conditions, arch.Facing, arch.Length)), curve => {
                    Point3d Floor(Point3d at) => at - arch.Up * ((at - arch.Span.Frame.Origin) * arch.Up);
                    Line sill = new(Floor(curve.PointAtEnd), Floor(curve.PointAtStart));
                    return [new(curve.PointAtEnd, sill.From), sill, new(sill.To, curve.PointAtStart)];
                }))
             from bay in Opening(conditions, arch, outline, through)
             select Seq(bay)).Bracket());

    private static IO<Brep> Opening(Conditions conditions, Arch arch, Curve outline, Interval through)
        => arch.Section.Bind(section => section.Middle.Filter(stone => section.Raised(stone) > 0d).Map(stone => (Section: section, Stone: stone))).Match(
            Some: key => (from plain in Scopes.Acquired(Solid(conditions, arch, depth => Placed(outline.DuplicateCurve, arch.Deep(depth)), through.T0, through.T1))
                          from intrados in Scopes.Acquired(arch.Shape.Profile.Line.Drawn(conditions, arch.Facing, arch.Length)).Bind(static made => made.Only)
                          from raised in Scopes.Acquired(Course(conditions, arch, key.Section, intrados, key.Section.Raised(key.Stone), [key.Stone]))
                          from block in Scopes.Acquired(Solid(conditions, arch, depth => Placed(raised[0].DuplicateCurve, arch.Deep(depth)), through.T0, through.T1))
                          from joined in new SolidBoolean(SetOperation.Union).Run(conditions, new Operands<Brep>([plain], [block]))
                          from only in joined.Only
                          select only).Bracket(),
            None: () => Solid(conditions, arch, depth => Placed(outline.DuplicateCurve, arch.Deep(depth)), through.T0, through.T1));
}
