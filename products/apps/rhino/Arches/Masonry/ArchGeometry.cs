using System.Numerics;
using Arches.Profiles;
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

internal sealed record ArchGeometry : IOperation<Arch, Shapes<GeometryBase>> {
    public IO<Shapes<GeometryBase>> Run(Conditions conditions, Arch arch)
        => arch.Section.Match(
            Some: _ => Products.Acquired(Stones(conditions, arch)).Bind(stones => new BrepCombination.Appended().Run(conditions, stones.Values)).Map(static whole => new Shapes<GeometryBase>(whole.Geometry)).Bracket(),
            None: () => Legged(conditions, arch, arch.Shape.Profile.Line.Drawn(conditions, arch.Facing, arch.Length), closed: false).Map(static line => new Shapes<GeometryBase>(line)));

    // --- [STONES]

    public static IO<Shapes<Brep>> Stones(Conditions conditions, Arch arch)
        => (from section in IO.lift(arch.Section.ToFin(Fault.Of(ArchReason.NoStones, subject: null)))
            from intrados in Products.Acquired(arch.Shape.Profile.Line.Drawn(conditions, arch.Facing, arch.Length)).Bind(static made => made.Only)
            let courses = toSeq(section.Stones.Map((stone, index) => (Stone: stone, Index: index)).GroupBy(row => section.Raised(row.Index))).Map(static course => (Raised: course.Key, Stones: toSeq(course).Strict())).Strict()
            from cut in Products.Acquired(Products.Transfer(courses.Map(course => Course(conditions, arch, section, intrados, course.Raised, course.Stones.Map(static row => row.Stone)))).Map(static made => made.Flatten().Strict()))
            let outlines = toSeq(courses.Bind(static course => course.Stones).Zip(cut).OrderBy(static row => row.First.Index)).Map(static row => row.Second).Strict()
            from blocks in Products.Acquired(Products.Transfer(outlines.Map(outline => Solid(conditions, arch, _ => outline, 0d, section.Ring.Depth * arch.Length))))
            from legs in Products.Acquired(Products.Transfer(Legs(arch, section).Map(outline => Solid(conditions, arch, outline, 0d, section.Ring.Depth * arch.Length))))
            from frames in IO.lift(arch.Row.Frames(arch))
            from bays in Products.Transfer((blocks + legs).Map(stone => new Arrayed(new FrameArray.Through(frames), arch.Span.Frame).Run(conditions, stone).Map(static copies => copies.Values)))
            select new Shapes<Brep>(toSeq(Range(0, frames.Count)).Bind(bay => bays.Choose(copies => copies.At(bay)).Choose(static copy => copy is Brep brep ? Some(brep) : None)).Strict())).Bracket();

    private static IO<Seq<Curve>> Course(Conditions conditions, Arch arch, RingSection section, Curve intrados, double raised, Seq<(double From, double To)> stones)
        => (from extrados in Products.Acquired(Extrados(conditions, arch, section, raised)).Bind(static made => made.Only)
            let cut = fun((double along) => new Line(arch.At(section.Inner(along)), arch.At(section.Outer(along, raised))))
            from outlines in new RailOutlines(stones.Map(stone => (cut(stone.From), cut(stone.To))).Strict()).Run(conditions, (intrados, extrados)).MapFail(static error => Fault.Of(ArchReason.JointMissed, subject: null, inner: error))
            select outlines.Values).Bracket();

    private static Seq<Func<double, Curve>> Legs(Arch arch, RingSection section) {
        (double floor, Complex springing, (_, double to)) = (-arch.Stilt / arch.Length, section.Outer(0d), section.Stones[0]);
        Complex outside = springing.Real < Strokes.Foot.Real ? springing : Strokes.Foot - section.Thickness(0d);
        int rows = int.Max(1, (int)double.Round(-floor / Complex.Abs(section.Outer(to) - springing), MidpointRounding.ToEven));
        return (from row in arch.Stilt > 0d ? toSeq(Range(0, rows)) : []
                let low = floor * (rows - row) / rows
                let high = floor * (rows - row - 1) / rows
                from side in Seq(1d, -1d)
                let corners = Seq<Complex>(new(side * Strokes.Foot.Real, low), new(side * Strokes.Foot.Real, high), new(side * outside.Real, row == rows - 1 ? outside.Imaginary : high), new(side * outside.Real, low))
                select new Func<double, Curve>(depth => arch.Drawn(corners.Add(corners[0]).Map(at => new Complex(at.Real, at.Imaginary > 0d ? at.Imaginary : at.Imaginary / arch.Widened(depth))).Strict()))).Strict();
    }

    // --- [EDGES]

    public static IO<Shapes<Curve>> Extrados(Conditions conditions, Arch arch, RingSection section, double raised)
        => (section.Aim.IsSome, section.Struck(raised)) switch {
            (true, _) => new CurveFit.Polygonal().Run(conditions, [arch.At(section.Outer(0d, raised)), arch.At(section.Outer(2d, raised))]),
            (_, { IsSome: true } chain) => IO.lift(chain.ToFin(Fault.Of(ArchReason.JointMissed, raised))).Bind(held => new CurveForm.Arcs(held) { Scale = arch.Length }.Run(conditions, arch.Facing)),
            _ => section.Rim(raised) switch {
                var (at, breaks) => new CurveForm.Function(t => at(t) switch { var edge => new Point3d(edge.Real * arch.Length, edge.Imaginary * arch.Length, 0d) }, new Interval(0d, breaks[breaks.Count / 2] * 2d)) { Breaks = breaks }.Run(conditions, arch.Facing),
            },
        };

    private static IO<Curve> Legged(Conditions conditions, Arch arch, IO<Shapes<Curve>> edge, bool closed)
        => (from drawn in Products.Acquired(edge).Bind(static made => made.Only)
            let floor = Seq(drawn.PointAtStart, drawn.PointAtEnd).Map(at => at - arch.Up * ((at - arch.Span.Frame.Origin) * arch.Up))
            from legs in Products.Acquired(Products.Many<Curve>(() => (arch.Stilt > 0d || closed ? Seq(new Line(floor[0], drawn.PointAtStart), new Line(drawn.PointAtEnd, floor[1])) : [])
                .Concat(closed ? Seq(new Line(floor[1], floor[0])) : []).Filter(leg => leg.Length > conditions.Tolerances.Absolute).Map(static leg => new LineCurve(leg)), required: false))
            from joined in new CurveCombination.Joined { PreserveDirection = !closed }.Run(conditions, drawn.Cons(legs.Map(static Curve (leg) => leg)).Strict())
            from only in joined.Only
            select only).Bracket();

    // --- [SOLIDS]

    private static IO<Brep> Solid(Conditions conditions, Arch arch, Func<double, Curve> outline, double front, double back)
        => arch.Ring.ForAll(static ring => ring.Square)
            ? (from extruded in Products.Acquired(new ProfileExtrusion.Each(arch.Span.Frame with { Origin = arch.Span.Frame.Origin + arch.Inward * front }, front - back).Run(conditions, [outline(0d)])).Bind(static made => made.Only)
               from solid in new BrepConversion { SplitKinkyFaces = true }.Run(conditions, extruded)
               from only in solid.Only
               select only).Bracket()
            : (from faces in Products.Acquired(Products.Many<Curve>(() => Seq(front, back).Map(depth => Moved(outline(depth), arch.Deep(depth)))))
               from sides in Products.Acquired(new Loft.Ruled().Run(conditions, faces)).Bind(static made => made.Only)
               from solid in new Recipe<Brep>(new BrepEdit.SplitKinks(), new BrepEdit.Cap()).Run(conditions, sides)
               from only in solid.Only
               select only).Bracket();

    private static Curve Moved(Curve outline, Transform motion) {
        Curve copy = outline.DuplicateCurve();
        return copy.Transform(motion) ? copy : outline;
    }

    public static IO<Shapes<Brep>> Voids(Conditions conditions, Arch arch, Interval through)
        => (from outline in Products.Acquired(Legged(conditions, arch, arch.Section.Match(
                Some: section => Extrados(conditions, arch, section, 0d),
                None: () => arch.Shape.Profile.Line.Drawn(conditions, arch.Facing, arch.Length)), closed: true))
            from bay in Products.Acquired(Solid(conditions, arch, _ => outline, through.T0, through.T1))
            from frames in IO.lift(arch.Row.Frames(arch))
            from bays in new Arrayed(new FrameArray.Through(frames), arch.Span.Frame).Run(conditions, bay)
            select new Shapes<Brep>(bays.Values.Choose(static copy => copy is Brep brep ? Some(brep) : None).Strict())).Bracket();
}
