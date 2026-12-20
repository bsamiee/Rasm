using Eto.Drawing;
using Grasshopper2.Components;
using Grasshopper2.Parameters.Standard;
using Grasshopper2.Types.Colour;
using Grasshopper2.Types.Fields;
using Grasshopper2.Types.Functions;
using Grasshopper2.Types.Shapes;
using Rasm.Geometry.Fields;
using Rasm.Geometry.Splines;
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
    private static readonly HashMap<Type, Wire> s_wires = toHashMap(Seq<Wire>(
        new Wire<Grasshopper2.Types.Shapes.Region>().Map<PlanarRegion>(
            static region => Fault.Unless(region.OuterCount is 1, RhinoReason.Mismatched, region.OuterCount).Bind(_ => ReadRegion(region, 0)),
            static planar => CheckedRegion(Grasshopper2.Types.Shapes.Region.CreateFromCurves(planar.Boundary, [.. planar.Holes]), 1, planar.Holes.Count)),
        new Wire<Transform>().Map<Decomposition>(
            static value => Decomposition.Of(value, RhinoMath.ZeroTolerance),
            static value => Matrix(value.Composed)),
        new Wire<Cage>().Map<BezierVolume>(
            static cage => BezierVolume.Validated(cage.UCount - 1, cage.VCount - 1, cage.WCount - 1, toSeq(
                from w in Enumerable.Range(0, cage.WCount)
                from v in Enumerable.Range(0, cage.VCount)
                from u in Enumerable.Range(0, cage.UCount)
                select cage[u, v, w].ToVector3D()).Strict()),
            static volume => new Cage(volume.UDegree + 1, volume.VDegree + 1, volume.WDegree + 1, [
                .. from u in Enumerable.Range(0, volume.UDegree + 1)
                   from v in Enumerable.Range(0, volume.VDegree + 1)
                   select Enumerable.Range(0, volume.WDegree + 1).Select(w => volume[u, v, w].ToPoint3d()).ToArray(),
            ])),
        new Wire<Grasshopper2.Types.Numeric.Angle>().Map<UnitsNet.Angle>(
            static angle => UnitsNet.Angle.FromRadians(Quantities.Exact(angle.Radians)),
            static angle => Grasshopper2.Types.Numeric.Angle.FromRadians(angle.Radians.ToDouble())),
        new Wire<Transform>().Map<Quaternion>(
            static transform => transform is { IsValid: true, IsRotation: true } ? Conversions.Turn(transform) : Fault.Of(RhinoReason.Mismatched, transform),
            static rotation => rotation is { IsValid: true, IsZero: false } && rotation.GetRotation(out Transform transform)
                ? Matrix(transform) : Fault.Of(RhinoReason.Mismatched, rotation)),
        new Wire<Colour>().Map<Unicolour>(static colour => ToUnicolour(colour), static colour => ToColour(colour)),
        new Wire<Colour>().Map<Color>(static colour => colour.ToEto(), static color => Colour.FromEto(color)),
        new Wire<Colour>().Map<System.Drawing.Color>(
            static colour => System.Drawing.Color.FromArgb(colour.ToEto().ToArgb()),
            static color => Colour.FromGdi(color)),
        new Wire<Grasshopper2.Types.Shapes.Region> { Pins = [AbsoluteTolerancePin.Id] }.Map<PlanarSubject>(
            static (_, region) => ReadSubject(region),
            static (at, planar) => at.Tolerance.Bind(tolerance => WriteRegion(planar, tolerance.Absolute))),
        Quantity(1, UnitsNet.Length.FromMeters, static length => length.Meters),
        Quantity(2, UnitsNet.Area.FromSquareMeters, static area => area.SquareMeters),
        Quantity(3, UnitsNet.Volume.FromCubicMeters, static volume => volume.CubicMeters),
        new Wire<Function>().ReadAs<Func<double, double>>(static function => Fin.Succ(function.Y)),
        new Wire<Function>().ReadAs<Law>(static function => new Law.Function(function.Y)),
        new Wire<Field>().ReadAs<Func<Point3d, double>>(static field => Capable(field, FieldType.Scalar).Map(static held => new Func<Point3d, double>(held.ScalarAt))),
        new Wire<Field>().ReadAs<Func<Point3d, Vector3d>>(static field => Capable(field, FieldType.Vector).Map(static held => new Func<Point3d, Vector3d>(held.VectorAt))),
        new Wire<Field>().ReadAs<Geometry.Fields.ScalarField>(static field => Capable(field, FieldType.Scalar)
            .Map(static Geometry.Fields.ScalarField (held) => new Geometry.Fields.ScalarField.Measured(point => held.ScalarAt(point.ToPoint3d()), None))),
        new Wire<Deform>().ReadAs<SpaceMorph>(static deform => Morphed(deform)),
        new Wire<Deform>().ReadAs<Func<Point3d, Point3d>>(static deform => Morphed(deform).Map(static morph => new Func<Point3d, Point3d>(morph.MorphPoint))),
        new Wire<Deform>().ReadAs<RhinoCommon.Modeling.Deformation.Morph>(static deform => Morphed(deform)
            .Map(static RhinoCommon.Modeling.Deformation.Morph (morph) => new RhinoCommon.Modeling.Deformation.Morph.Host(morph))))
        .Map(static wire => (wire.Item, wire)));

    internal static Option<Wire> For(Side side, Type value) => s_wires.Find(value).Filter(wire => side is Side.Input || wire.CanWrite);

    internal static Option<Wire> Paired(Type value) => s_wires.Find(value).Filter(static wire => wire.CanInitialize && wire.CanWrite);

    internal static Unicolour ToUnicolour(Colour colour) => Oklab(colour.WithSpace(Grasshopper2.Types.Colour.Space.Oklab));

    internal static Colour ToColour(Unicolour colour) => Colour.FromOklab(colour.Oklab.L, colour.Oklab.A, colour.Oklab.B, (float)colour.Alpha.A);

    // --- [ROWS]

    private static Unicolour Oklab(Colour oklab) => new(ColourSpace.Oklab, oklab[0], oklab[1], oklab[2], oklab.Alpha);

    private static Wire<TQuantity> Quantity<TQuantity>(int power, Func<UnitsNet.QuantityValue, TQuantity> made, Func<TQuantity, UnitsNet.QuantityValue> based) where TQuantity : notnull
        => new Wire<double> { Pins = [UnitSystemPin.Id] }.Map(
            (at, number) => from valid in Fault.Unless(RhinoMath.IsValidDouble(number), RhinoReason.Invalid, number)
                            from unit in at.Length
                            from factor in Factor(unit, LengthUnit.Meters, power)
                            select made(Quantities.Exact(number) * factor),
            (at, quantity) => from unit in at.Length
                              from factor in Factor(LengthUnit.Meters, unit, power)
                              let number = (based(quantity) * factor).ToDouble()
                              from valid in Fault.Unless(RhinoMath.IsValidDouble(number), RhinoReason.OutOfRange, quantity)
                              select number);

    private static Fin<UnitsNet.QuantityValue> Factor(LengthUnit source, LengthUnit destination, int power)
        => LengthUnit.Scale(in source, in destination) is > 0d and < double.PositiveInfinity and var scale
            ? UnitsNet.QuantityValue.Pow(Quantities.Exact(scale), power)
            : Fault.Of(RhinoReason.OutOfRange, (source, destination));

    private static Fin<PlanarSubject> ReadSubject(Grasshopper2.Types.Shapes.Region region) {
        (Seq<Error> failures, Seq<PlanarRegion> regions) = toSeq(Enumerable.Range(0, region.OuterCount))
            .Map(index => Try.lift(() => ReadRegion(region, index)).Run()).Strict().Partition();
        return failures.IsEmpty ? new PlanarSubject(region.Plane) { Regions = regions }
            : Calls.Disposed(regions.Bind(static row => Seq(row.Boundary) + row.Holes)).Return(Error.Many(failures));
    }

    private static Fin<PlanarRegion> ReadRegion(Grasshopper2.Types.Shapes.Region region, int index)
        => region.ToCurves(index) switch {
            [var boundary, .. var holes] curves => PlanarRegion.Validated(boundary, toSeq(holes))
                .MapFail(error => curves.Iter(static curve => curve.Dispose()).Return(error)),
            _ => Fault.Of(RhinoReason.Missing, region, index),
        };

    private static Fin<Grasshopper2.Types.Shapes.Region> WriteRegion(PlanarSubject planar, double tolerance)
        => from supported in Fault.Unless(planar.Points.IsEmpty && planar.Curves.IsEmpty, RhinoReason.Unsupported, planar)
           from valid in Fault.Unless(planar.Plane.IsValid, RhinoReason.Invalid, planar.Plane)
           let local = Transform.PlaneToPlane(planar.Plane, Plane.WorldXY)
           from coplanar in planar.Regions.Traverse((PlanarRegion region) => (Seq(region.Boundary) + region.Holes)
               .Traverse(curve => Coplanar(curve, local, tolerance)).As()).As()
           from region in planar.Regions.IsEmpty ? Grasshopper2.Types.Shapes.Region.Empty(planar.Plane) : CheckedRegion(Grasshopper2.Types.Shapes.Region.CreateFromCurves(planar.Plane,
               [.. planar.Regions.Map(static row => row.Boundary)], [.. planar.Regions.Map(static row => row.Holes.ToArray())]),
               planar.Regions.Count, planar.Regions.Sum(static row => row.Holes.Count))
           select region;

    private static Fin<Unit> Coplanar(Curve curve, Transform local, double tolerance)
        => curve.GetBoundingBox(local) switch {
            { IsValid: true } bounds when double.Max(double.Abs(bounds.Min.Z), double.Abs(bounds.Max.Z)) <= tolerance => unit,
            _ => Fault.Of(RhinoReason.OutOfRange, curve),
        };

    private static Fin<Grasshopper2.Types.Shapes.Region> CheckedRegion(Grasshopper2.Types.Shapes.Region? region, int outerCount, int innerCount)
        => region is { } held && held.OuterCount == outerCount && held.InnerCount == innerCount
            ? held
            : Fault.Of(RhinoReason.Mismatched, (Expected: (outerCount, innerCount), Actual: (region?.OuterCount, region?.InnerCount)));

    private static Fin<Transform> Matrix(Transform value)
        => value is { IsValid: true, IsAffine: true } ? value : Fault.Of(RhinoReason.Invalid, value);

    private static Fin<Field> Capable(Field field, FieldType required) => Fault.Unless(field.Type.HasFlag(required), RhinoReason.Mismatched, (field.Type, required)).Map(_ => field);

    private static Fin<SpaceMorph> Morphed(Deform deform) => Optional(deform.CreateMorph()).ToFin(Fault.Of(RhinoReason.Missing, deform));
}
