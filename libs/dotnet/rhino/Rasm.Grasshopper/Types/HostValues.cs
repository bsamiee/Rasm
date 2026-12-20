using Grasshopper2.Components;
using Grasshopper2.Parameters.Standard;
using Grasshopper2.Types.Colour;
using Grasshopper2.Types.Fields;
using Grasshopper2.Types.Functions;
using Grasshopper2.Types.Shapes;
using Rasm.Geometry.Fields;
using Rasm.Geometry.Splines;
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

// --- [MODELS] --------------------------------------------------------------------------

internal abstract record HostPair {
    internal abstract Type Host { get; }
    internal abstract Wire Wire { get; }
    internal abstract Fin<object> Decoded(object held);
    internal abstract Fin<object> Encoded(object value);
}

internal sealed record HostPair<THost, TValue>(Func<THost, Fin<TValue>> Read, Func<TValue, Fin<THost>> Write) : HostPair where THost : notnull where TValue : notnull {
    internal override Type Host => typeof(THost);
    internal override Wire Wire { get; } = new Wire<THost>().Map(Read, Write);
    internal override Fin<object> Decoded(object held) => Conversions.Cast<THost>(held).Bind(Read).Map(static object (value) => value);
    internal override Fin<object> Encoded(object value) => Conversions.Cast<TValue>(value).Bind(Write).Map(static object (held) => held);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class HostValues {
    private static readonly HashMap<Type, HostPair> s_paired = toHashMap(Seq<(Type, HostPair)>(
        (typeof(PlanarRegion), new HostPair<Region, PlanarRegion>(
            static region => Fault.Unless(region.OuterCount is 1, RhinoReason.Mismatched, region.OuterCount).Bind(_ => ReadRegion(region, 0)),
            static planar => CheckedRegion(Region.CreateFromCurves(planar.Boundary, [.. planar.Holes]), 1, planar.Holes.Count))),
        (typeof(Decomposition), new HostPair<Transform, Decomposition>(
            static value => Decomposition.Of(value, RhinoMath.ZeroTolerance),
            static value => Matrix(value.Composed))),
        (typeof(BezierVolume), new HostPair<Cage, BezierVolume>(
            static cage => BezierVolume.Validated(cage.UCount - 1, cage.VCount - 1, cage.WCount - 1, toSeq(
                from w in Enumerable.Range(0, cage.WCount)
                from v in Enumerable.Range(0, cage.VCount)
                from u in Enumerable.Range(0, cage.UCount)
                select cage[u, v, w].ToVector3D()).Strict()),
            static volume => new Cage(volume.UDegree + 1, volume.VDegree + 1, volume.WDegree + 1, [
                .. from u in Enumerable.Range(0, volume.UDegree + 1)
                   from v in Enumerable.Range(0, volume.VDegree + 1)
                   select Enumerable.Range(0, volume.WDegree + 1).Select(w => volume[u, v, w].ToPoint3d()).ToArray(),
            ]))),
        (typeof(UnitsNet.Angle), new HostPair<Grasshopper2.Types.Numeric.Angle, UnitsNet.Angle>(
            static angle => UnitsNet.Angle.FromRadians(Quantities.Exact(angle.Radians)),
            static angle => Grasshopper2.Types.Numeric.Angle.FromRadians(angle.Radians.ToDouble()))),
        (typeof(Quaternion), new HostPair<Transform, Quaternion>(
            static transform => transform is { IsValid: true, IsRotation: true } ? Conversions.Turn(transform) : Fault.Of(RhinoReason.Mismatched, transform),
            static rotation => rotation is { IsValid: true, IsZero: false } && rotation.GetRotation(out Transform transform)
                ? Matrix(transform) : Fault.Of(RhinoReason.Mismatched, rotation))),
        (typeof(Unicolour), new HostPair<Colour, Unicolour>(static colour => ToUnicolour(colour), static colour => ToColour(colour))),
        (typeof(Eto.Drawing.Color), new HostPair<Colour, Eto.Drawing.Color>(static colour => colour.ToEto(), static color => Colour.FromEto(color))),
        (typeof(System.Drawing.Color), new HostPair<Colour, System.Drawing.Color>(
            static colour => System.Drawing.Color.FromArgb(colour.ToEto().ToArgb()),
            static color => Colour.FromGdi(color)))));

    private static readonly HashMap<Type, Wire> s_written = toHashMap(Seq<(Type, Wire)>(
        (typeof(PlanarSubject), new Wire<Region> { Pins = [AbsoluteTolerancePin.Id] }.Map(
            static (_, region) => toSeq(Enumerable.Range(0, region.OuterCount))
                .Traverse(index => ReadRegion(region, index)).As().Map(regions => new PlanarSubject(region.Plane) { Regions = regions }),
            static (at, planar) => at.Tolerance.Bind(tolerance => WriteRegion(planar, tolerance.Absolute)))),
        (typeof(UnitsNet.Length), Quantity(1, UnitsNet.Length.FromMeters, static length => length.Meters)),
        (typeof(UnitsNet.Area), Quantity(2, UnitsNet.Area.FromSquareMeters, static area => area.SquareMeters)),
        (typeof(UnitsNet.Volume), Quantity(3, UnitsNet.Volume.FromCubicMeters, static volume => volume.CubicMeters))));

    private static readonly HashMap<Type, Wire> s_read = toHashMap(Seq<(Type, Wire)>(
        (typeof(Func<double, double>), Reading<Function, Func<double, double>>(static (_, function) => Fin.Succ(function.Y))),
        (typeof(Law), Reading<Function, Law>(static (_, function) => new Law.Function(function.Y))),
        (typeof(Func<Point3d, double>), Reading<Field, Func<Point3d, double>>(static (_, field) => Capable(field, FieldType.Scalar).Map(static held => new Func<Point3d, double>(held.ScalarAt)))),
        (typeof(Func<Point3d, Vector3d>),
            Reading<Field, Func<Point3d, Vector3d>>(static (_, field) => Capable(field, FieldType.Vector).Map(static held => new Func<Point3d, Vector3d>(held.VectorAt)))),
        (typeof(ScalarField), Reading<Field, ScalarField>(static (_, field) => Capable(field, FieldType.Scalar)
            .Map(static ScalarField (held) => new ScalarField.Measured(point => held.ScalarAt(point.ToPoint3d()), None)))),
        (typeof(SpaceMorph), Reading<Deform, SpaceMorph>(static (_, deform) => Morphed(deform))),
        (typeof(Func<Point3d, Point3d>), Reading<Deform, Func<Point3d, Point3d>>(static (_, deform) => Morphed(deform).Map(static morph => new Func<Point3d, Point3d>(morph.MorphPoint)))),
        (typeof(RhinoCommon.Modeling.Deformation.Morph), Reading<Deform, RhinoCommon.Modeling.Deformation.Morph>(static (_, deform) => Morphed(deform)
            .Map(static RhinoCommon.Modeling.Deformation.Morph (morph) => new RhinoCommon.Modeling.Deformation.Morph.Host(morph))))));

    // --- [WIRES]

    internal static Option<Wire> For(Side side, Type value)
        => Paired(value).Map(static pair => pair.Wire) || s_written.Find(value) || (side switch {
            Side.Input => s_read.Find(value),
            Side.Output => None,
        });

    internal static Option<HostPair> Paired(Type value) => s_paired.Find(value);

    internal static Unicolour ToUnicolour(Colour colour) => Oklab(colour.WithSpace(Grasshopper2.Types.Colour.Space.Oklab));

    internal static Colour ToColour(Unicolour colour) => Colour.FromOklab(colour.Oklab.L, colour.Oklab.A, colour.Oklab.B, (float)colour.Alpha.A);

    // --- [ROWS]

    private static Unicolour Oklab(Colour oklab) => new(ColourSpace.Oklab, oklab[0], oklab[1], oklab[2], oklab.Alpha);

    private static Wire<TValue> Reading<THost, TValue>(Func<Solving, THost, Fin<TValue>> read) where THost : notnull where TValue : notnull
        => new Wire<THost>().Map(read, static (_, _) => Fault.Of(RhinoReason.Unwritable, typeof(TValue)));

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

    private static Fin<PlanarRegion> ReadRegion(Region region, int index)
        => region.ToCurves(index) switch {
            [var boundary, .. var holes] curves => PlanarRegion.Validated(boundary, toSeq(holes))
                .MapFail(error => curves.Iter(static curve => curve.Dispose()).Return(error)),
            _ => Fault.Of(RhinoReason.Missing, region, index),
        };

    private static Fin<Region> WriteRegion(PlanarSubject planar, double tolerance)
        => from supported in Fault.Unless(planar.Points.IsEmpty && planar.Curves.IsEmpty, RhinoReason.Unsupported, planar)
           from valid in Fault.Unless(planar.Plane.IsValid, RhinoReason.Invalid, planar.Plane)
           let local = Transform.PlaneToPlane(planar.Plane, Plane.WorldXY)
           from coplanar in planar.Regions.Traverse((PlanarRegion region) => (Seq(region.Boundary) + region.Holes)
               .Traverse(curve => Coplanar(curve, local, tolerance)).As()).As()
           from region in planar.Regions.IsEmpty ? Fin.Succ(Region.Empty(planar.Plane)) : CheckedRegion(Region.CreateFromCurves(planar.Plane,
               [.. planar.Regions.Map(static row => row.Boundary)], [.. planar.Regions.Map(static row => row.Holes.ToArray())]),
               planar.Regions.Count, planar.Regions.Sum(static row => row.Holes.Count))
           select region;

    private static Fin<Unit> Coplanar(Curve curve, Transform local, double tolerance)
        => curve.GetBoundingBox(local) switch {
            { IsValid: true } bounds when double.Max(double.Abs(bounds.Min.Z), double.Abs(bounds.Max.Z)) <= tolerance => unit,
            _ => Fault.Of(RhinoReason.OutOfRange, curve),
        };

    private static Fin<Region> CheckedRegion(Region? region, int outerCount, int innerCount)
        => region is { } held && held.OuterCount == outerCount && held.InnerCount == innerCount
            ? held
            : Fault.Of(RhinoReason.Mismatched, (Expected: (outerCount, innerCount), Actual: (region?.OuterCount, region?.InnerCount)));

    private static Fin<Transform> Matrix(Transform value)
        => value is { IsValid: true, IsAffine: true } ? value : Fault.Of(RhinoReason.Invalid, value);

    private static Fin<Field> Capable(Field field, FieldType required) => Fault.Unless(field.Type.HasFlag(required), RhinoReason.Mismatched, (field.Type, required)).Map(_ => field);

    private static Fin<SpaceMorph> Morphed(Deform deform) => Optional(deform.CreateMorph()).ToFin(Fault.Of(RhinoReason.Missing, deform));
}
