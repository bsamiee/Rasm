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
        (typeof(PlanarRegion), new Wire<Region>().Map<PlanarRegion>(
            static (_, region) =>
                from single in Fault.Unless(region.OuterCount is 1, RhinoReason.Mismatched, region.OuterCount)
                let curves = toSeq(region.ToCurves(0))
                from boundary in curves.Head.ToFin(Fault.Of(RhinoReason.Missing, region))
                from planar in PlanarRegion.Validated(boundary, curves.Tail)
                select planar,
            static (_, planar) => Region.CreateFromCurves(planar.Boundary, [.. planar.Holes]))),
        (typeof(BezierVolume), new Wire<Cage>().Map<BezierVolume>(
            static (_, cage) => BezierVolume.Validated(cage.UCount - 1, cage.VCount - 1, cage.WCount - 1, toSeq(Enumerable.Range(0, cage.WCount))
                .Bind(w => toSeq(Enumerable.Range(0, cage.VCount)).Bind(v => toSeq(Enumerable.Range(0, cage.UCount)).Map(u => cage[u, v, w].ToVector3D())))),
            static (_, volume) => new Cage(volume.UDegree + 1, volume.VDegree + 1, volume.WDegree + 1, [
                .. Enumerable.Range(0, volume.UDegree + 1).SelectMany(u => Enumerable.Range(0, volume.VDegree + 1).Select(v => Enumerable.Range(0, volume.WDegree + 1)
                    .Select(w => volume.Controls[(w * (volume.VDegree + 1) + v) * (volume.UDegree + 1) + u].ToPoint3d())
                    .ToArray())),
            ]))),
        (typeof(UnitsNet.Angle), new Wire<Grasshopper2.Types.Numeric.Angle>().Map<UnitsNet.Angle>(
            static (_, angle) => UnitsNet.Angle.FromRadians(Quantities.Exact(angle.Radians)),
            static (_, angle) => Grasshopper2.Types.Numeric.Angle.FromRadians(angle.Radians.ToDouble()))),
        (typeof(Quaternion), new Wire<Transform>().Map<Quaternion>(
            static (_, transform) => transform.GetQuaternion(out Quaternion rotation) ? rotation : Fault.Of(RhinoReason.Mismatched, transform),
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
        (typeof(Func<double, double>), Reading<Function, Func<double, double>>(static (_, function) => Fin.Succ<Func<double, double>>(function.Y))),
        (typeof(Law), Reading<Function, Law>(static (_, function) => new Law.Function(function.Y))),
        (typeof(Func<Point3d, double>), Reading<Field, Func<Point3d, double>>(static (_, field) => Scalar(field).Map(static held => new Func<Point3d, double>(held.ScalarAt)))),
        (typeof(Func<Point3d, Vector3d>), Reading<Field, Func<Point3d, Vector3d>>(static (_, field) => Fin.Succ<Func<Point3d, Vector3d>>(field.VectorAt))),
        (typeof(Rasm.Geometry.ScalarField), Reading<Field, Rasm.Geometry.ScalarField>(static (_, field) => Scalar(field)
            .Map(static Rasm.Geometry.ScalarField (held) => new Rasm.Geometry.ScalarField.Measured(point => held.ScalarAt(point.ToPoint3d()), None)))),
        (typeof(SpaceMorph), Reading<Deform, SpaceMorph>(static (_, deform) => Morphed(deform))),
        (typeof(Func<Point3d, Point3d>), Reading<Deform, Func<Point3d, Point3d>>(static (_, deform) => Morphed(deform).Map(static morph => new Func<Point3d, Point3d>(morph.MorphPoint)))),
        (typeof(Rasm.RhinoCommon.Modeling.Deformation.Morph), Reading<Deform, Rasm.RhinoCommon.Modeling.Deformation.Morph>(static (_, deform) => Morphed(deform)
            .Map(static Rasm.RhinoCommon.Modeling.Deformation.Morph (morph) => new Rasm.RhinoCommon.Modeling.Deformation.Morph.Host(morph))))));

    // --- [WIRES]

    internal static Option<Wire> Read(Type value) => s_read.Find(value) || Written(value);

    internal static Option<Wire> Written(Type value) => s_written.Find(value);

    // --- [ROWS]

    private static Wire<TValue> Reading<THost, TValue>(Func<Solving, THost, Fin<TValue>> read) where THost : notnull where TValue : notnull
        => new() { Carrier = Some<Wire>(new Wire<THost>()), Decode = (at, held) => Conversions.Cast<THost>(held).Bind(value => read(at, value)) };

    private static Wire<TQuantity> Quantity<TQuantity>(int power, Func<UnitsNet.QuantityValue, TQuantity> made, Func<TQuantity, UnitsNet.QuantityValue> based) where TQuantity : notnull
        => new Wire<double>().Map<TQuantity>(
            (at, number) => made(Quantities.Exact(number * double.Pow(LengthUnit.Scale(at.Length, in LengthUnit.Meters), power))),
            (at, quantity) => (based(quantity) * double.Pow(LengthUnit.Scale(in LengthUnit.Meters, at.Length), power)).ToDouble());

    private static Fin<Field> Scalar(Field field) => Fault.Unless(field.Type.HasFlag(FieldType.Scalar), RhinoReason.Mismatched, field.Type).Map(_ => field);

    private static Fin<SpaceMorph> Morphed(Deform deform) => Optional(deform.CreateMorph()).ToFin(Fault.Of(RhinoReason.Missing, deform));
}
