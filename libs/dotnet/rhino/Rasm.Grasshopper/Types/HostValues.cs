using Grasshopper2.Components;
using Grasshopper2.Types.Colour;
using Grasshopper2.Types.Fields;
using Grasshopper2.Types.Functions;
using Grasshopper2.Types.Shapes;
using Rasm.Geometry;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Ports;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Modeling.Planar;
using Rhino;
using Wacton.Unicolour;

namespace Rasm.Grasshopper.Types;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class HostValues {
    private static readonly HashMap<Type, Wire> s_written = toHashMap(Seq<(Type, Wire)>(
        (typeof(PlanarRegion), new Wire<Region>().Map(
            static (_, region) =>
                from single in Fault.Unless(region.OuterCount is 1, RhinoReason.Mismatched, region.OuterCount)
                let curves = toSeq(region.ToCurves(0))
                from boundary in curves.Head.ToFin(Fault.Of(RhinoReason.Missing, region))
                from planar in PlanarRegion.Validated(boundary, curves.Tail)
                select planar,
            static (_, planar) => Region.CreateFromCurves(planar.Boundary, [.. planar.Holes]))),
        (typeof(BezierVolume), new Wire<Cage>().Map(
            static (_, cage) => BezierVolume.Validated(cage.UCount - 1, cage.VCount - 1, cage.WCount - 1, toSeq(
                from w in Enumerable.Range(0, cage.WCount)
                from v in Enumerable.Range(0, cage.VCount)
                from u in Enumerable.Range(0, cage.UCount)
                select cage[u, v, w].ToVector3D()).Strict()),
            static (_, volume) => {
                (int width, int height, int depth) = (volume.UDegree + 1, volume.VDegree + 1, volume.WDegree + 1);
                return new Cage(width, height, depth, [
                    .. from u in Enumerable.Range(0, width)
                       from v in Enumerable.Range(0, height)
                       select Enumerable.Range(0, depth).Select(w => volume[u, v, w].ToPoint3d()).ToArray(),
                ]);
            })),
        (typeof(UnitsNet.Angle), new Wire<Grasshopper2.Types.Numeric.Angle>().Map<UnitsNet.Angle>(
            static (_, angle) => UnitsNet.Angle.FromRadians(Quantities.Exact(angle.Radians)),
            static (_, angle) => Grasshopper2.Types.Numeric.Angle.FromRadians(angle.Radians.ToDouble()))),
        (typeof(Quaternion), new Wire<Transform>().Map(
            static (_, transform) => transform.IsRotation ? Conversions.Turn(transform) : Fault.Of(RhinoReason.Mismatched, transform),
            static (_, rotation) => rotation.GetRotation(out Transform transform) ? transform : Fault.Of(RhinoReason.Mismatched, rotation))),
        (typeof(Unicolour), new Wire<Colour>().Map<Unicolour>(
            static (_, colour) => {
                Colour oklab = colour.WithSpace(Grasshopper2.Types.Colour.Space.Oklab);
                return new Unicolour(ColourSpace.Oklab, oklab[0], oklab[1], oklab[2], oklab.Alpha);
            },
            static (_, colour) => Colour.FromOklab(colour.Oklab.L, colour.Oklab.A, colour.Oklab.B, (float)colour.Alpha.A))),
        (typeof(Eto.Drawing.Color), new Wire<Colour>().Map<Eto.Drawing.Color>(static (_, colour) => colour.ToEto(), static (_, color) => Colour.FromEto(color))),
        (typeof(System.Drawing.Color), new Wire<Colour>().Map<System.Drawing.Color>(
            static (_, colour) => System.Drawing.Color.FromArgb(colour.ToEto().ToArgb()),
            static (_, color) => Colour.FromGdi(color))),
        (typeof(UnitsNet.Length), Quantity(1, UnitsNet.Length.FromMeters, static length => length.Meters)),
        (typeof(UnitsNet.Area), Quantity(2, UnitsNet.Area.FromSquareMeters, static area => area.SquareMeters)),
        (typeof(UnitsNet.Volume), Quantity(3, UnitsNet.Volume.FromCubicMeters, static volume => volume.CubicMeters))));

    private static readonly HashMap<Type, Wire> s_read = toHashMap(Seq<(Type, Wire)>(
        (typeof(Func<double, double>), Reading<Function, Func<double, double>>(static (_, function) => Fin.Succ(function.Y))),
        (typeof(Law), Reading<Function, Law>(static (_, function) => new Law.Function(function.Y))),
        (typeof(Func<Point3d, double>), Reading<Field, Func<Point3d, double>>(static (_, field) => Capable(field, FieldType.Scalar).Map(static held => new Func<Point3d, double>(held.ScalarAt)))),
        (typeof(Func<Point3d, Vector3d>),
            Reading<Field, Func<Point3d, Vector3d>>(static (_, field) => Capable(field, FieldType.Vector).Map(static held => new Func<Point3d, Vector3d>(held.VectorAt)))),
        (typeof(Geometry.ScalarField), Reading<Field, Geometry.ScalarField>(static (_, field) => Capable(field, FieldType.Scalar)
            .Map(static Geometry.ScalarField (held) => new Geometry.ScalarField.Measured(point => held.ScalarAt(point.ToPoint3d()), None)))),
        (typeof(SpaceMorph), Reading<Deform, SpaceMorph>(static (_, deform) => Morphed(deform))),
        (typeof(Func<Point3d, Point3d>), Reading<Deform, Func<Point3d, Point3d>>(static (_, deform) => Morphed(deform).Map(static morph => new Func<Point3d, Point3d>(morph.MorphPoint)))),
        (typeof(RhinoCommon.Modeling.Deformation.Morph), Reading<Deform, RhinoCommon.Modeling.Deformation.Morph>(static (_, deform) => Morphed(deform)
            .Map(static RhinoCommon.Modeling.Deformation.Morph (morph) => new RhinoCommon.Modeling.Deformation.Morph.Host(morph))))));

    // --- [WIRES]

    internal static Option<Wire> For(Side side, Type value)
        => s_written.Find(value) || (side switch {
            Side.Input => s_read.Find(value),
            Side.Output => None,
        });

    // --- [ROWS]

    private static Wire<TValue> Reading<THost, TValue>(Func<Solving, THost, Fin<TValue>> read) where THost : notnull where TValue : notnull
        => new Wire<THost>().Map(read, static (_, _) => Fault.Of(RhinoReason.Unwritable, typeof(TValue)));

    private static Wire<TQuantity> Quantity<TQuantity>(int power, Func<UnitsNet.QuantityValue, TQuantity> made, Func<TQuantity, UnitsNet.QuantityValue> based) where TQuantity : notnull
        => new Wire<double> { Pins = [Grasshopper2.Parameters.Standard.UnitSystemPin.Id] }.Map<TQuantity>(
            (at, number) => at.Length.Map(unit => made(Quantities.Exact(number * double.Pow(LengthUnit.Scale(in unit, in LengthUnit.Meters), power)))),
            (at, quantity) => at.Length.Map(unit => (based(quantity) * double.Pow(LengthUnit.Scale(in LengthUnit.Meters, in unit), power)).ToDouble()));

    private static Fin<Field> Capable(Field field, FieldType required) => Fault.Unless(field.Type.HasFlag(required), RhinoReason.Mismatched, (field.Type, required)).Map(_ => field);

    private static Fin<SpaceMorph> Morphed(Deform deform) => Optional(deform.CreateMorph()).ToFin(Fault.Of(RhinoReason.Missing, deform));
}
