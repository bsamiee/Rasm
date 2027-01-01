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
using Rasm.Traversals;
using Rhino.Collections;
using Rhino.DocObjects;

namespace Arches;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ArchStone(Arch Bay, int Row, MasonryUnit Unit) {
    internal const double Drawn = 3e-5;

    public static Fin<Seq<ArchStone>> Of(Arch bay, int row, double tolerance)
        => bay.Ring.IsNone ? Seq<ArchStone>() : bay.Stonework.Map(section =>
            section.Units(tolerance / bay.Length, bay.Floor).Map(unit => new ArchStone(bay, row, unit)).Strict());

    public static Seq<ArchStone> Shown(Arch bay, int row = 0) => Of(bay, row, Drawn * bay.Length).ToOption().IfNone([]);

    public Interval Through => Unit.Through(Bay.Depth, Bay.Length) switch { var (front, back) => new(front, back) };

    // --- [OUTLINES]

    public Seq<Complex> Face => Unit.Face.Flattened(Drawn)[0];

    public (Seq<Point3d> Front, Seq<Point3d> Back) Outline
        => Face switch { var face => (face.Map(Bay.Projected(Through.T0)).Strict(), face.Map(Bay.Projected(Through.T1)).Strict()) };

    public Seq<(Point3d Front, Point3d Back)> Corners {
        get {
            Func<Complex, Point3d> front = Bay.Projected(Through.T0);
            Func<Complex, Point3d> back = Bay.Projected(Through.T1);
            return (Unit.Beds is { IsEmpty: false } beds && !Bay.Ring.Exists(static ring => ring.CourseHeight > 0d)
                ? beds.Bind(static bed => Seq(bed.Intrados, bed.Extrados)) : Unit.Face.Shell.Map(static corner => corner.Position)).Map(at => (front(at), back(at)));
        }
    }

    public Seq<double> Measures
        => Seq(Through.T0, Through.T1).Bind(depth => {
            Func<Complex, Point3d> project = Bay.Projected(depth);
            return Unit.Face.Shell.Cons(Unit.Face.Holes).Bind(ring => ((double)ring.Count).Cons(
                ring.Bind(corner => project(corner.Position) switch { var at => Seq(at.X, at.Y, at.Z, corner.Bulge) })));
        }).Strict();

    // --- [DATA]

    public Key Identity
        => new Key.Path([new Key.Ordinal((uint)Row), new Key.Ordinal(unchecked((uint)Unit.Address.Course)), new Key.Ordinal(unchecked((uint)Unit.Address.Place)),
            .. Unit.Address.Layer is 0 ? Seq<Key>() : Seq<Key>(new Key.Ordinal(unchecked((uint)Unit.Address.Layer)))]);

    public Fin<Unit> Describe(ObjectAttributes attributes, Option<double> volume = default) {
        ArchivableDictionary data = new();
        string role = !Unit.Kind.Is(UnitKind.Jamb) ? Unit.Kind.Name : Unit.Address.Place < 0 ? "Left jamb" : "Right jamb";
        return Fault.Unless(data.Set(nameof(Bay), Row + 1) && data.Set("Role", role) && volume.ForAll(held => data.Set(nameof(VolumeMassProperties.Volume), held))
            && data.Set(nameof(UnitAddress.Layer), Unit.Address.Layer) && data.Set(nameof(UnitAddress.Course), Unit.Address.Course) && data.Set(nameof(UnitAddress.Place), Unit.Address.Place)
            && (Unit.Beds is not [var start, var end] || Measured(start, end)) && attributes.UserDictionary.Set("Stone", data), RhinoReason.Unwritable, (Row, Unit.Address));

        bool Measured(Joint start, Joint end)
            => data.Set("IntradosLength", Unit.Lengths.Intrados * Bay.Length) && data.Set("ExtradosLength", Unit.Lengths.Extrados * Bay.Length)
                && data.Set("StartBedAngle", start.Span.Phase) && data.Set("EndBedAngle", end.Span.Phase);
    }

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
        return (InstanceSeries.Measured("Stone", Seq(layer, Through.Length * double.Sign(Bay.Inward * face.ZAxis)) + ends), frame);

        double Snapped(double value) => double.Round(2d * value / tolerance, MidpointRounding.ToEven) * tolerance / 2d;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ArchGeometry {

    // --- [PARTS]

    public static Fin<Seq<ObjectPart>> Parts(Conditions conditions, Arch arch) {
        return from bays in arch.Bays
               from rows in Rows(bays, conditions.Tolerances.Absolute)
               select bays.Map((bay, row) => bay.Ring.IsNone
                   ? Seq(new ObjectPart(new Key.Ordinal((uint)row), bay.Contour.Bind(static at => Seq(at.X, at.Y, at.Z)).Strict(),
                       SoffitOf(conditions, bay).Map(static GeometryBase (curve) => curve)))
                   : (row is 0 ? CrownFirst(rows[row]) : rows[row]).Map(stone => new ObjectPart(stone.Identity, stone.Measures,
                       Solid(conditions, stone).Map(static GeometryBase (solid) => solid)) {
                       Dress = Some<Func<ObjectAttributes, Fin<Unit>>>(attributes => stone.Describe(attributes)),
                   })).Flatten().Strict();

        static Seq<ArchStone> CrownFirst(Seq<ArchStone> stones) => stones.Partition(static stone => stone.Unit.Address is { Place: 0, Course: 0, Layer: 0 })
            switch { var (crown, others) => crown + others };
    }

    public static IO<GeometryBase> Run(Conditions conditions, Arch arch)
        => !arch.HasLines
            ? Scopes.Acquired(Stones(conditions, arch)).Bind(stones => BrepCombination.Appended.Single(conditions, stones.Values)).Map(static GeometryBase (solid) => solid).Bracket()
            : IO.lift(() => arch.Bays.Bind(static bays => bays is [var only] ? Fin.Succ(only) : Fault.Of(RhinoReason.Mismatched, bays.Count)))
                .Bind(bay => SoffitOf(conditions, bay)).Map(static GeometryBase (curve) => curve);

    // --- [SOFFITS]

    private static IO<Curve> SoffitOf(Conditions conditions, Arch arch) {
        ProfileLine line = arch.Shape.Profile.Line;
        Rhino.Geometry.Plane frame = arch.Facing;
        IO<Curve> profile = line switch {
            ProfileLine.Struck struck => struck.Whole.Match(whole => Placed(whole), () =>
                IO.lift(struck.Half.Mirrored(Complex.Zero, Complex.ImaginaryOne)).Bind(opposite =>
                    Scopes.Acquired(Scopes.Transfer(Seq(Placed(struck.Half), Placed(opposite.Reversed()))))
                        .Bind(halves => new CurveCombination.Chained { PreserveDirection = true }.Single(conditions, halves)).Bracket())),
            ProfileLine.Camber { Rise: 0d } or ProfileLine.Ramp { Level: ProfileLine.Camber { Rise: 0d } }
                => Calls.Of<Curve>(() => new LineCurve(arch.Foot(left: true), arch.Foot(left: false))),
            ProfileLine.Catenary or ProfileLine.Ramp { Level: ProfileLine.Catenary } => Hung(),
            ProfileLine.Camber or ProfileLine.Parabola or ProfileLine.Ellipse or ProfileLine.Ramp => IO.lift(line.Curve()).Bind(curve => Placed(curve)),
        };
        return arch.Springing > 0d
            ? Scopes.Acquired(profile).Bind(curve =>
                new CurveCombination.Chained { From = arch.Span.Start, To = arch.Span.End, PreserveDirection = true }.Single(conditions, [curve])).Bracket()
            : profile;

        IO<Curve> Placed(CurveShape shape) => new CurveForm.Placed(shape) { Scale = arch.Length }.Run(conditions, frame);

        IO<Curve> Hung() {
            IO<Curve> level = new Catenary.Through(arch.Up, arch.Top).Single(conditions, (arch.At(ArchProfile.Foot), arch.At(-ArchProfile.Foot)));
            return line.Slope is 0d ? level : level.Using(
                Step.Transformed<Curve>(Transform.Shear(frame, frame.XAxis + line.Slope * frame.YAxis, frame.YAxis, frame.ZAxis)).Run,
                static (curve, result) => result.Exists(next => ReferenceEquals(curve, next)) ? unitIO : IO.lift(curve.Dispose));
        }
    }

    // --- [STONES]

    public static Fin<Seq<ArchStone>> Laid(Conditions conditions, Arch arch)
        => arch.Bays.Bind(bays => Rows(bays, conditions.Tolerances.Absolute)).Map(static rows => rows.Flatten().Strict());

    internal static Fin<Seq<Seq<ArchStone>>> Rows(Seq<Arch> bays, double tolerance)
        => bays.Map((bay, row) => ArchStone.Of(bay, row, tolerance)).Traverse(identity).As().Map(rows => Sprung(rows.Strict(), tolerance));

    internal static Seq<(Arch Bay, Seq<ArchStone> Stones)> Shown(Arch arch) {
        Seq<Arch> bays = arch.Stood;
        return bays.Zip(Sprung(bays.Map(ArchStone.Shown).Strict(), ArchStone.Drawn * arch.Length), static (bay, stones) => (bay, stones)).Strict();
    }

    public static IO<Shapes<Brep>> Stones(Conditions conditions, Arch arch)
        => IO.lift(() => Laid(conditions, arch)).Bind(stones => Scopes.Transfer(stones.Map(stone => Solid(conditions, stone)))).Map(static solids => new Shapes<Brep>(solids));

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

    private static Seq<Seq<ArchStone>> Sprung(Seq<Seq<ArchStone>> bays, double tolerance) {
        return bays.Exists(static row => row.Head.Exists(static stone => stone.Bay.Ends.Shared)) ? Shared() : bays;

        Seq<Seq<ArchStone>> Shared() {
            Seq<(Seq<ArchStone> Left, Seq<ArchStone> Right)> joins = bays.Tail.Scan((Left: Seq<ArchStone>(), Right: bays[0]), (pair, row) => (
                from near in Foot(pair.Right, left: false)
                from far in Foot(row, left: true)
                from one in Joined(near, far, tolerance)
                select (pair.Right.Map(stone => ReferenceEquals(stone, near) ? one : stone).Strict(),
                    row.Filter(stone => !ReferenceEquals(stone, far)).Strict())).IfNone((pair.Right, row))).Strict();
            return joins.Tail.Map(static pair => pair.Left).Add(joins[^1].Right);
        }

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

    // --- [VOIDS]

    public static IO<Shapes<Brep>> Voids(Conditions conditions, Arch arch, Seq<(int Bay, Interval Depth)> through)
        => from bays in IO.lift(() => arch.Bays)
           from voids in Scopes.Transfer(through.Map(cut =>
               from bay in IO.lift(() => bays.At(cut.Bay).ToFin(Fault.Of(ArchReason.NoArch, cut.Bay)))
               from face in IO.lift(() => Opening(conditions.Tolerances.Absolute / bay.Length, bay, bay.Floor - 2d * conditions.Tolerances.Absolute / bay.Length))
               from solid in Solid(conditions, bay, face, cut.Depth)
               select solid))
           select new Shapes<Brep>(voids);

    public static Fin<Placed<MasonryOpening>> Lining(Conditions conditions, Arch bay, Seq<ArchStone> stones, uint work, double metres) {
        (double tolerance, double scale) = (conditions.Tolerances.Absolute, bay.Length * metres);
        return from face in Opening(tolerance / bay.Length, bay, bay.Floor)
               select new Placed<MasonryOpening>(bay.Facing.Origin, bay.Facing.XAxis / metres, bay.Up / metres, bay.Inward / metres, new MasonryOpening(face.Placed(0d, scale)) {
                   Back = bay.Ring.Filter(static ring => !ring.Square).Map(_ => bay.Splayed(face, bay.Depth).Placed(0d, scale)),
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
