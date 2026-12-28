using System.ComponentModel;
using System.Numerics;
using Rasm.Editing;
using Rasm.Geometry.Curves;
using Rasm.Masonry;
using Rasm.Masonry.Arches;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Solids;
using Rhino.DocObjects;

namespace Arches.Modeling;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ArchGeometry {

    // --- [PARTS]

    public static Fin<Seq<ObjectPart>> Parts(Conditions conditions, Arch arch)
        => arch.Ring.IsSome
            ? Laid(conditions, arch).Map(rows => {
                (Seq<(int Row, ArchStone Stone)> crown, Seq<(int Row, ArchStone Stone)> others) = rows.Partition(static row => row is { Row: 0, Stone.IsCrown: true });
                return (crown + others).Map(row => new ObjectPart(row.Stone.Identity(row.Row), row.Stone.Measures, Solid(conditions, row.Stone).Map(static GeometryBase (solid) => solid)) {
                    Dress = Some<Func<ObjectAttributes, Fin<Unit>>>(attributes => row.Stone.Describe(attributes, row.Row)),
                }).Strict();
            })
            : Bays(arch).Map(bays => bays.Map((bay, row) => new ObjectPart(new Key.Ordinal((uint)row),
                bay.Contour.Bind(static at => Seq(at.X, at.Y, at.Z)).Strict(), SoffitOf(conditions, bay).Map(static GeometryBase (curve) => curve))).Strict());

    public static IO<GeometryBase> Run(Conditions conditions, Arch arch)
        => arch.Ring.IsSome
            ? Scopes.Acquired(Stones(conditions, arch)).Bind(stones => BrepCombination.Appended.Single(conditions, stones.Values)).Map(static GeometryBase (solid) => solid).Bracket()
            : IO.lift(() => Bays(arch).Bind(static bays => bays is [var only] ? Fin.Succ(only) : Fault.Of(RhinoReason.Mismatched, bays.Count)))
                .Bind(bay => SoffitOf(conditions, bay)).Map(static GeometryBase (curve) => curve);

    internal static Fin<Seq<Arch>> Bays(Arch arch) => arch.Bays.Bind(bays => Fault.Unless(!bays.IsEmpty, ArchReason.NoArch, arch.Row.Bays).Map(_ => bays));

    // --- [SOFFITS]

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
                Some: whole => new CurveForm.Placed(whole) { Scale = span }.Run(conditions, frame),
                None: () => (from near in Scopes.Acquired(new CurveForm.Placed(struck.Half) { Scale = span }.Run(conditions, frame))
                             from opposite in IO.lift(struck.Half.Mirrored(Complex.Zero, Complex.ImaginaryOne))
                             from far in Scopes.Acquired(new CurveForm.Placed(opposite.Reversed()) { Scale = span }.Run(conditions, frame))
                             from joined in new CurveCombination.Chained { PreserveDirection = true }.Single(conditions, [near, far])
                             select joined).Bracket()),
            ProfileLine.Level => Calls.Of<Curve>(() => new LineCurve(At(ArchProfile.Foot), At(-ArchProfile.Foot))),
            ProfileLine.Camber { Rise: var rise } => IO.lift(ParametricCurve.Spline.Conic(
                    new(ArchProfile.Foot.Real * span, 0d, 0d), new(0d, 2d * rise / (1d - 4d * rise * rise) * span, 0d), new(-ArchProfile.Foot.Real * span, 0d, 0d),
                    (1d - 4d * rise * rise) / 2d))
                .Bind(segment => new CurveForm.Placed(segment).Run(conditions, frame)),
            ProfileLine.Catenary { Rise: var rise } => new Catenary.Through(frame.YAxis, At(new(0d, rise)))
                .Single(conditions, (At(ArchProfile.Foot), At(-ArchProfile.Foot))),
            ProfileLine.Parabola { Rise: var rise } => CurveFit.ParabolaFromVertex
                .Run(conditions, [At(ArchProfile.Foot), At(new(0d, rise)), At(-ArchProfile.Foot)]),
            ProfileLine.Ellipse { Center: 0d } round => Elliptic(round, 0d, new Interval(0d, double.Pi)),
            ProfileLine.Ellipse pointed => (from near in Scopes.Acquired(Elliptic(pointed, pointed.Center, new Interval(0d, pointed.Turn)))
                                            from far in Scopes.Acquired(Elliptic(pointed, -pointed.Center, new Interval(double.Pi - pointed.Turn, double.Pi)))
                                            from joined in new CurveCombination.Chained { PreserveDirection = true }.Single(conditions, [near, far])
                                            select joined).Bracket(),
        };

        IO<Curve> Elliptic(ProfileLine.Ellipse line, double center, Interval turn)
            => new CurveForm.Placed(new CurveShape.EllipticArc(
                new Ellipse(Rhino.Geometry.Plane.WorldXY with { Origin = new(center, 0d, 0d) }, -line.HalfWidth, line.HalfHeight), turn)) { Scale = span }.Run(conditions, frame);
    }

    // --- [STONES]

    [Description("Stones of every arch of the row from its left foot, each with the number of its arch")]
    public static Fin<Seq<(int Row, ArchStone Stone)>> Laid(Conditions conditions, Arch arch)
        => from bays in Bays(arch)
           from laid in bays.Traverse(bay => ArchStone.Of(bay, conditions.Tolerances.Absolute)).As()
           select laid.Map(static (stones, row) => stones.Map(stone => (Row: row, Stone: stone))).Flatten().Strict();

    public static IO<Shapes<Brep>> Stones(Conditions conditions, Arch arch)
        => IO.lift(() => Laid(conditions, arch)).Bind(rows => Scopes.Transfer(rows.Map(row => Solid(conditions, row.Stone)))).Map(static solids => new Shapes<Brep>(solids));

    internal static IO<Brep> Solid(Conditions conditions, ArchStone stone) => Solid(conditions, stone.Bay, stone.Unit.Face, stone.Through);

    private static IO<Brep> Solid(Conditions conditions, Arch bay, ArcPolygon face, Interval through) {
        double sense = double.Sign(bay.Inward * bay.Facing.ZAxis);
        return IO.lift(() => Fault.Unless(through.Length > conditions.Tolerances.Absolute, ArchReason.DepthClosed, through)
                .Bind(_ => Fault.Unless(Seq(through.T0, through.T1).ForAll(depth => bay.Widened(depth) is > 0d and < double.PositiveInfinity), ArchReason.JambsCross, through)))
            >> new OutlineSolid(bay.Facing, new Interval(sense * through.T0, sense * through.T1)) {
                Scale = bay.Length,
                Drafted = bay.Ring.ForAll(static ring => ring.Square) ? None
                    : Some<Func<ArcPolygon, double, ArcPolygon>>((outline, distance) => bay.Splayed(outline, sense * distance)),
            }.Run(conditions, face);
    }

    // --- [VOIDS]

    public static IO<Shapes<Brep>> Voids(Conditions conditions, Arch arch, Seq<(int Bay, Interval Depth)> through)
        => from bays in IO.lift(() => Bays(arch))
           from voids in Scopes.Transfer(through.Map(cut =>
               from bay in IO.lift(() => bays.At(cut.Bay).ToFin(Fault.Of(ArchReason.NoArch, cut.Bay)))
               from face in IO.lift(() => Opening(conditions.Tolerances.Absolute / bay.Length, bay))
               from solid in Solid(conditions, bay, face, cut.Depth)
               select solid))
           select new Shapes<Brep>(voids);

    private static Fin<ArcPolygon> Opening(double tolerance, Arch bay) {
        double floor = bay.Floor - 2d * tolerance;
        return bay.Section.Match(
            Some: section => Fault.Unless(section.JointsFit, MasonryReason.JointsWide, section.Ring.Joint).Map(_ => section.Opening(0d, tolerance, floor)),
            None: () => bay.Shape.Profile.Line.Opening(tolerance, floor));
    }
}
