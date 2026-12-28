using System.ComponentModel;
using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Editing;
using Rasm.Geometry.Curves;
using Rasm.Geometry.Statics;
using Rasm.Masonry;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.Units;
using Rhino.Collections;
using Rhino.DocObjects;

namespace Arches;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ArchStone(Arch Bay, MasonryUnit Unit) {
    internal const double Drawn = 3e-5;

    public bool IsCrown => Unit.Address is { Place: 0, Course: 0, Layer: 0 };

    public Interval Through {
        get {
            (double front, double back) = Unit.Through(Bay.Depth, Bay.Length);
            return new(front, back);
        }
    }

    public Seq<double> Measures
        => Seq(Through.T0, Through.T1).Bind(depth => Bay.Splayed(Unit.Face, depth).Shell.Bind(corner => {
            Point3d at = Bay.At(corner.Position) + depth * Bay.Inward;
            return Seq(at.X, at.Y, at.Z, corner.Bulge);
        })).Strict();

    internal (DefinitionMetadata Definition, Rhino.Geometry.Plane Frame) Form(int layer, double tolerance) {
        Complex along = Complex.FromPolarCoordinates(1d, Unit.Along.Phase);
        Rhino.Geometry.Plane face = Bay.Facing;
        Rhino.Geometry.Plane frame = new(Bay.At(Unit.Middle) + Through.T0 * Bay.Inward, along.Real * face.XAxis + along.Imaginary * face.YAxis,
            along.Real * face.YAxis - along.Imaginary * face.XAxis);
        Seq<double> ends = Seq(Through.T0, Through.T1).Bind(depth => {
            ArcPolygon profile = Bay.Ring.ForAll(static ring => ring.Square) ? Unit.Face : Bay.Splayed(Unit.Face, depth);
            return profile.Shell.Cons(profile.Holes).Bind(ring => ((double)ring.Count).Cons(ring.Bind(corner => {
                Complex at = Bay.Length * (corner.Position - Unit.Middle) / along;
                return Seq(Snapped(at.Real), Snapped(at.Imaginary), corner.Bulge);
            })));
        });
        return (InstanceSeries.Measured("Stone", Seq((double)layer, Through.Length * double.Sign(Bay.Inward * face.ZAxis)) + ends), frame);

        double Snapped(double value) => double.Round(2d * value / tolerance, MidpointRounding.ToEven) * tolerance / 2d;
    }

    public Key Identity(int row)
        => new Key.Path([new Key.Ordinal((uint)row), new Key.Ordinal(unchecked((uint)Unit.Address.Course)), new Key.Ordinal(unchecked((uint)Unit.Address.Place)),
            .. Unit.Address.Layer is 0 ? Seq<Key>() : Seq<Key>(new Key.Ordinal(unchecked((uint)Unit.Address.Layer)))]);

    // --- [READING]

    public static Fin<Seq<ArchStone>> Of(Arch bay, double tolerance)
        => bay.Stonework.Map(section => section.Units(tolerance / bay.Length, bay.Floor).Map(unit => new ArchStone(bay, unit)).Strict());

    public static Seq<ArchStone> Shown(Arch bay) => Of(bay, Drawn * bay.Length).ToOption().IfNone([]);

    // --- [OUTLINES]

    public Seq<Complex> Face => Unit.Face.Flattened(Drawn)[0];

    public (Seq<Point3d> Front, Seq<Point3d> Back) Outline => (Bay.At(Face).Map(Bay.AtDepth(Through.T0)).Strict(), Bay.At(Face).Map(Bay.AtDepth(Through.T1)).Strict());

    public Seq<(Point3d Front, Point3d Back)> Corners
        => (Unit.Beds.IsEmpty || Bay.Ring.Exists(static ring => ring.CourseHeight > 0d) ? Unit.Face.Shell.Map(static corner => corner.Position) : Unit.Beds.Bind(static bed => Seq(bed.Intrados, bed.Extrados)))
            .Map(at => Bay.At(at)).Map(at => (Bay.AtDepth(Through.T0)(at), Bay.AtDepth(Through.T1)(at)));

    // --- [DATA]

    public Fin<Unit> Describe(ObjectAttributes attributes, int row, Option<double> volume = default) {
        ArchivableDictionary data = new();
        string role = !Unit.Kind.Is(UnitKind.Jamb) ? Unit.Kind.Name : Unit.Address.Place < 0 ? "Left jamb" : "Right jamb";
        return Fault.Unless(data.Set("Bay", row + 1) && data.Set(nameof(UnitAddress.Layer), Unit.Address.Layer) && data.Set(nameof(UnitAddress.Course), Unit.Address.Course) && data.Set(nameof(UnitAddress.Place), Unit.Address.Place)
            && data.Set("Role", role) && volume.ForAll(held => data.Set(nameof(VolumeMassProperties.Volume), held)) && (Unit.Beds is not [var start, var end] || Measured(start, end))
            && attributes.UserDictionary.Set("Stone", data), RhinoReason.Unwritable, (row, Unit.Address));

        bool Measured(Joint start, Joint end)
            => data.Set("IntradosLength", Unit.Lengths.Intrados * Bay.Length) && data.Set("ExtradosLength", Unit.Lengths.Extrados * Bay.Length)
                && data.Set("StartBedAngle", start.Span.Phase) && data.Set("EndBedAngle", end.Span.Phase);
    }
}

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
        return arch.Springing > 0d
            ? Scopes.Acquired(profile).Bind(curve =>
                new CurveCombination.Chained { From = arch.Span.Start, To = arch.Span.End, PreserveDirection = true }.Single(conditions, [curve])).Bracket()
            : profile;
    }

    private static IO<Curve> Soffit(Conditions conditions, Arch arch) {
        (Rhino.Geometry.Plane frame, double span) = (arch.Facing, arch.Length);
        Point3d At(Complex at) => frame.PointAt(at.Real * span, at.Imaginary * span);
        return arch.Shape.Profile.Line switch {
            ProfileLine.Ramp ramp => Scopes.Acquired(Soffit(conditions, arch with { Shape = arch.Shape with { Slope = 0d }, Stilt = arch.Springing }))
                .Bind(curve => Scopes.Transfer(Calls.Of<Curve>(() => curve.ToNurbsCurve()), spline => {
                    Transform shear = Transform.PlaneToPlane(Rhino.Geometry.Plane.WorldXY, frame) * (Transform.Identity with { M10 = ramp.Slope })
                        * Transform.PlaneToPlane(frame, Rhino.Geometry.Plane.WorldXY);
                    return Calls.Accepted(() => spline.Transform(shear)).Map(_ => spline);
                })).Bracket(),
            ProfileLine.Struck struck => struck.Whole.Match(
                Some: whole => new CurveForm.Placed(whole) { Scale = span }.Run(conditions, frame),
                None: () => IO.lift(struck.Half.Mirrored(Complex.Zero, Complex.ImaginaryOne)).Bind(opposite => Joined(
                    new CurveForm.Placed(struck.Half) { Scale = span }.Run(conditions, frame), new CurveForm.Placed(opposite.Reversed()) { Scale = span }.Run(conditions, frame)))),
            ProfileLine.Camber { Rise: 0d } => Calls.Of<Curve>(() => new LineCurve(At(ArchProfile.Foot), At(-ArchProfile.Foot))),
            ProfileLine.Camber { Rise: var rise } => IO.lift(ParametricCurve.Spline.Conic(
                    new(ArchProfile.Foot.Real * span, 0d, 0d), new(0d, 2d * rise / (1d - 4d * rise * rise) * span, 0d), new(-ArchProfile.Foot.Real * span, 0d, 0d),
                    (1d - 4d * rise * rise) / 2d))
                .Bind(segment => new CurveForm.Placed(segment).Run(conditions, frame)),
            ProfileLine.Catenary { Rise: var rise } => new Catenary.Through(frame.YAxis, At(new(0d, rise)))
                .Single(conditions, (At(ArchProfile.Foot), At(-ArchProfile.Foot))),
            ProfileLine.Parabola { Rise: var rise } => CurveFit.ParabolaFromVertex
                .Run(conditions, [At(ArchProfile.Foot), At(new(0d, rise)), At(-ArchProfile.Foot)]),
            ProfileLine.Ellipse { Center: 0d } round => Elliptic(round, 0d, new Interval(0d, double.Pi)),
            ProfileLine.Ellipse pointed => Joined(Elliptic(pointed, pointed.Center, new Interval(0d, pointed.Turn)),
                Elliptic(pointed, -pointed.Center, new Interval(double.Pi - pointed.Turn, double.Pi))),
        };

        IO<Curve> Joined(IO<Curve> near, IO<Curve> far)
            => Scopes.Acquired(Scopes.Transfer(Seq(near, far))).Bind(halves => new CurveCombination.Chained { PreserveDirection = true }.Single(conditions, halves)).Bracket();

        IO<Curve> Elliptic(ProfileLine.Ellipse line, double center, Interval turn)
            => new CurveForm.Placed(new CurveShape.EllipticArc(
                new Ellipse(Rhino.Geometry.Plane.WorldXY with { Origin = new(center, 0d, 0d) }, -line.HalfWidth, line.HalfHeight), turn)) { Scale = span }.Run(conditions, frame);
    }

    // --- [STONES]

    [Description("Stones of every arch of the row from its left foot, each with the number of its arch")]
    public static Fin<Seq<(int Row, ArchStone Stone)>> Laid(Conditions conditions, Arch arch)
        => from bays in Bays(arch)
           from laid in bays.Traverse(bay => ArchStone.Of(bay, conditions.Tolerances.Absolute)).As()
           select Sprung(laid.Strict(), conditions.Tolerances.Absolute).Map(static (stones, row) => stones.Map(stone => (Row: row, Stone: stone))).Flatten().Strict();

    internal static Seq<(Arch Bay, Seq<ArchStone> Stones)> Shown(Arch arch) {
        Seq<Arch> bays = arch.Stood;
        return bays.Zip(Sprung(bays.Map(ArchStone.Shown).Strict(), ArchStone.Drawn * arch.Length), static (bay, stones) => (bay, stones)).Strict();
    }

    [Description("The stones of a row, those at the foot of two neighbors made one where the row shares its springers. The arch on the left keeps it")]
    private static Seq<Seq<ArchStone>> Sprung(Seq<Seq<ArchStone>> bays, double tolerance) {
        return !bays.Exists(static row => row.Head.Exists(static stone => stone.Bay.Ends.Shared)) ? bays : toSeq(Range(0, int.Max(0, bays.Count - 1))).Fold(bays, (held, bay) => (
            from near in Foot(held[bay], left: false)
            from far in Foot(held[bay + 1], left: true)
            from one in Joined(near, far, tolerance)
            select held.Map((row, index) => index == bay ? row.Map(stone => ReferenceEquals(stone, near) ? one : stone).Strict()
                : index == bay + 1 ? row.Filter(stone => !ReferenceEquals(stone, far)).Strict() : row).Strict()).IfNone(held));

        static Option<ArchStone> Foot(Seq<ArchStone> row, bool left)
            => row.Head.Map(static stone => stone.Bay).Filter(bay => bay.Ends.Shared && (left ? bay.Ends.Left : bay.Ends.Right).IsSome)
                .Bind(static bay => bay.Section).Bind(section => row.Find(stone => section.AtFoot(stone.Unit.Address, left)));
    }

    private static Option<ArchStone> Joined(ArchStone near, ArchStone far, double tolerance) {
        Arch bay = near.Bay;
        Complex origin = Into(Complex.Zero);
        bool alike = Seq(near, far).ForAll(static stone => stone.Bay.Ring.ForAll(static ring => ring.Square)) && double.Abs(near.Through.T0 - far.Through.T0) <= tolerance
            && double.Abs(near.Through.T1 - far.Through.T1) <= tolerance;
        return alike && near.Unit.Face.Union(far.Unit.Face.Placed(origin, Into(Complex.One) - origin), tolerance / bay.Length) is [{ Holes.IsEmpty: true } face]
            ? Some(near with {
                Unit = MasonryUnit.Of(UnitKind.Springer with { Projection = near.Unit.Kind.Projection }, near.Unit.Address, face, Complex.ImaginaryOne)
                with { Depth = near.Unit.Depth, Work = near.Unit.Work }
            }) : None;

        Complex Into(Complex at) => far.Bay.At(at).ToComplex(bay.Facing) / bay.Length;
    }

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
               from face in IO.lift(() => Opening(conditions.Tolerances.Absolute / bay.Length, bay, bay.Floor - 2d * conditions.Tolerances.Absolute / bay.Length))
               from solid in Solid(conditions, bay, face, cut.Depth)
               select solid))
           select new Shapes<Brep>(voids);

    [Description("What the arch leaves on a wall for whoever lays its bricks. The axes take meters into the model, z into the wall")]
    public static Fin<Placed<MasonryOpening>> Lining(Conditions conditions, Arch bay, Seq<ArchStone> stones, uint work, double metres) {
        (double tolerance, double scale) = (conditions.Tolerances.Absolute, bay.Length * metres);
        return from face in Opening(tolerance / bay.Length, bay, bay.Floor)
               select new Placed<MasonryOpening>(bay.Facing.Origin, bay.Facing.XAxis / metres, bay.Up / metres, bay.Inward / metres, new MasonryOpening(face.Placed(0d, scale)) {
                   Back = Conversions.Present(!bay.Ring.ForAll(static ring => ring.Square), bay.Splayed(face, bay.Depth).Placed(0d, scale)),
                   Span = scale,
                   Ends = bay.Ends.Scaled(metres),
                   Depth = bay.Depth * metres,
                   Units = stones.Map(stone => stone.Unit.Placed(0d, scale) with { Work = work }).Strict(),
               });
    }

    private static Fin<ArcPolygon> Opening(double tolerance, Arch bay, double floor)
        => bay.Ring.IsSome ? bay.Stonework.Map(section => section.Opening(0d, tolerance, floor)) : bay.Shape.Profile.Line.Opening(tolerance, floor);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class ArchObjects {
    public static CustomObjectDefinition<Arch> Definition { get; } = new(
        DictionaryCodec.Json<Arch>(nameof(Arch), version: 4),
        ArchGeometry.Run,
        static (arch, motion) => arch.Moved(motion)) {
        Shell = static geometry => geometry switch {
            Curve curve => new ArchCurveObject(curve),
            Brep brep => new ArchBrepObject(brep),
            _ => Fault.Of(RhinoReason.Unsupported, geometry.ObjectType),
        },
        Accept = Some<Func<Conditions, Arch, Fin<Arch>>>(static (conditions, arch) => arch.Accepted(conditions.Tolerances.Absolute)),
        Parts = Some(ArchGeometry.Parts),
        Description = ("arch", "arches"),
    };
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[Guid("0328037c-264c-4563-9343-08d885e7d8ac")]
internal sealed class ArchCurveObject : DefinedCurveObject<ArchCurveObject, Arch>, IDefined<CustomObjectDefinition<Arch>> {
    public ArchCurveObject() { }

    public ArchCurveObject(Curve curve) : base(curve) { }

    public static CustomObjectDefinition<Arch> Definition => ArchObjects.Definition;
}

[Guid("8fd97f96-9558-4296-9895-fd0f5c6f56c2")]
internal sealed class ArchBrepObject : DefinedBrepObject<ArchBrepObject, Arch>, IDefined<CustomObjectDefinition<Arch>> {
    public ArchBrepObject() { }

    public ArchBrepObject(Brep brep) : base(brep) { }

    public static CustomObjectDefinition<Arch> Definition => ArchObjects.Definition;
}
