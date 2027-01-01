using Eto.Drawing;
using Grasshopper2.Components;
using Grasshopper2.Parameters.Standard;
using Grasshopper2.Types.Colour;
using Grasshopper2.Types.Fields;
using Grasshopper2.Types.Functions;
using Grasshopper2.Types.Shapes;
using Rasm.Geometry.Curves;
using Rasm.Grasshopper.Components;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Units;
using Rhino;
using Wacton.Unicolour;

namespace Rasm.Grasshopper.Parameters;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class HostValues {
    private static readonly HashMap<Type, PortCodec> s_codecs = toHashMap(Seq<PortCodec>(
        new PortCodec<Grasshopper2.Types.Shapes.Region>().Map(
            static region => Fault.Unless(region.OuterCount is 1, RhinoReason.Mismatched, region.OuterCount).Bind(_ => ReadRegion(region, 0)),
            static planar => CheckedRegion(Grasshopper2.Types.Shapes.Region.CreateFromCurves(planar.Boundary, [.. planar.Holes]), 1, planar.Holes.Count)),
        new PortCodec<Transform>().Map(
            static value => Decomposition.Of(value, RhinoMath.ZeroTolerance),
            static value => Matrix(value.Composed)),
        new PortCodec<Cage>().Map(
            static cage => ControlNet.Bezier([cage.UCount - 1, cage.VCount - 1, cage.WCount - 1], toSeq(
                from w in Enumerable.Range(0, cage.WCount)
                from v in Enumerable.Range(0, cage.VCount)
                from u in Enumerable.Range(0, cage.UCount)
                select cage[u, v, w].ToVector3D()).Strict()),
            static net => Fault.Unless(net.Axes.Count is 3 && !net.IsRational && net.Axes.ForAll(static axis => axis is { IsBezier: true, Count: >= 2 and <= 8 }),
                    RhinoReason.Unsupported, (net.Axes.Count, net.IsRational))
                .Map(_ => new Cage(net.Axes[0].Count, net.Axes[1].Count, net.Axes[2].Count, [
                    .. from u in Enumerable.Range(0, net.Axes[0].Count)
                       from v in Enumerable.Range(0, net.Axes[1].Count)
                       select Enumerable.Range(0, net.Axes[2].Count).Select(w => net[u, v, w].ToPoint3d()).ToArray(),
                ]))),
        new PortCodec<Grasshopper2.Types.Numeric.Angle>().Map<UnitsNet.Angle>(
            static angle => UnitsNet.Angle.FromRadians(Quantities.Exact(angle.Radians)),
            static angle => Grasshopper2.Types.Numeric.Angle.FromRadians(angle.Radians.ToDouble())),
        new PortCodec<Transform>().Map(
            static transform => transform is { IsValid: true, IsRotation: true } ? Conversions.Turn(transform) : Fault.Of(RhinoReason.Mismatched, transform),
            static rotation => rotation is { IsValid: true, IsZero: false } && rotation.GetRotation(out Transform transform)
                ? Matrix(transform) : Fault.Of(RhinoReason.Mismatched, rotation)),
        new PortCodec<Colour>().Map<Unicolour>(static colour => ToUnicolour(colour), static colour => ToColour(colour)),
        new PortCodec<Colour>().Map<Color>(static colour => colour.ToEto(), static color => Colour.FromEto(color)),
        new PortCodec<Colour>().Map<System.Drawing.Color>(
            static colour => System.Drawing.Color.FromArgb(colour.ToEto().ToArgb()),
            static color => Colour.FromGdi(color)),
        new PortCodec<Grasshopper2.Types.Shapes.Region> { Pins = [AbsoluteTolerancePin.Id] }.Map(
            static (_, region) => ReadSubject(region),
            static (at, planar) => at.Tolerance.Bind(tolerance => WriteRegion(planar, tolerance.Absolute))),
        Recognized(static (surface, tolerance) => Conversions.Present(surface.TryGetFiniteCylinder(out Cylinder cylinder, tolerance), cylinder), static cylinder => cylinder.ToRevSurface()),
        Recognized(static (surface, tolerance) => Conversions.Present(surface.TryGetCone(out Cone cone, tolerance), cone), static cone => cone.ToRevSurface()),
        Recognized(static (surface, tolerance) => Conversions.Present(surface.TryGetTorus(out Torus torus, tolerance), torus), static torus => torus.ToRevSurface()),
        Quantity<UnitsNet.Length>(),
        Quantity<UnitsNet.Area>(),
        Quantity<UnitsNet.Volume>(),
        new PortCodec<Function>().ReadAs(static function => Fin.Succ(function.Y)),
        new PortCodec<Function>().ReadAs<Law>(static function => new Law(function.Y)),
        new PortCodec<Field>().ReadAs(static field => Capable(field, FieldType.Scalar).Map(static held => new Func<Point3d, double>(held.ScalarAt))),
        new PortCodec<Field>().ReadAs(static field => Capable(field, FieldType.Vector).Map(static held => new Func<Point3d, Vector3d>(held.VectorAt))),
        new PortCodec<Field>().ReadAs(static field => Capable(field, FieldType.Scalar)
            .Map(static Geometry.ScalarField (held) => new Geometry.ScalarField.Function(point => held.ScalarAt(point.ToPoint3d()), None))),
        new PortCodec<Deform>().ReadAs(static deform => Morphed(deform)),
        new PortCodec<Deform>().ReadAs(static deform => Morphed(deform).Map(static morph => new Func<Point3d, Point3d>(morph.MorphPoint))),
        new PortCodec<Deform>().ReadAs(static deform => Morphed(deform)
            .Map(static RhinoCommon.Modeling.Deformation.Morph (morph) => new RhinoCommon.Modeling.Deformation.Morph.Host(morph))))
        .Map(static codec => (codec.Item, codec)));

    // --- [CODECS]

    internal static Option<PortCodec> For(Side side, Type value) => s_codecs.Find(value).Filter(codec => side is Side.Input || codec.CanWrite);
    internal static Option<PortCodec> Paired(Type value) => s_codecs.Find(value).Filter(static codec => codec.CanInitialize && codec.CanWrite);

    private static PortCodec<TPrimitive> Recognized<TPrimitive>(Func<Surface, double, Option<TPrimitive>> read, Func<TPrimitive, Surface?> write) where TPrimitive : notnull
        => new PortCodec<Surface> { Pins = [AbsoluteTolerancePin.Id] }.Map(
            (at, surface) => at.Tolerance.Bind(tolerance => read(surface, tolerance.Absolute).ToFin(Fault.Of(RhinoReason.Mismatched, (surface.GetType(), typeof(TPrimitive))))),
            (_, primitive) => Optional(write(primitive)).ToFin(Fault.Of(RhinoReason.Invalid, primitive)));

    private static PortCodec<TQuantity> Quantity<TQuantity>() where TQuantity : struct, UnitsNet.IQuantityOfType<TQuantity> {
        UnitsNet.UnitKey meters = TQuantity.Info.BaseUnitInfo.UnitKey;
        static Fin<UnitsNet.QuantityValue> Factor(LengthUnit source, LengthUnit destination)
            => LengthUnit.Scale(in source, in destination) is > 0d and < double.PositiveInfinity and var scale
                ? UnitsNet.QuantityValue.Pow(Quantities.Exact(scale), TQuantity.Info.BaseDimensions.Length)
                : Fault.Of(RhinoReason.OutOfRange, (source, destination));

        return new PortCodec<double> { Pins = [UnitSystemPin.Id] }.Map<TQuantity>(
            (at, number) => from valid in Fault.Unless(RhinoMath.IsValidDouble(number), RhinoReason.Invalid, number)
                            from unit in at.Length
                            from factor in Factor(unit, LengthUnit.Meters)
                            select TQuantity.Create(Quantities.Exact(number) * factor, meters),
            (at, quantity) => from unit in at.Length
                              from factor in Factor(LengthUnit.Meters, unit)
                              let number = (UnitsNet.UnitConverter.Default.ConvertValue(quantity.Value, quantity.UnitKey, meters) * factor).ToDouble()
                              from valid in Fault.Unless(RhinoMath.IsValidDouble(number), RhinoReason.OutOfRange, quantity)
                              select number);
    }

    // --- [COLOUR]

    internal static Unicolour ToUnicolour(Colour colour) {
        Colour oklab = colour.WithSpace(Grasshopper2.Types.Colour.Space.Oklab);
        return new(ColourSpace.Oklab, oklab[0], oklab[1], oklab[2], oklab.Alpha);
    }

    internal static Colour ToColour(Unicolour colour) => Colour.FromOklab(colour.Oklab.L, colour.Oklab.A, colour.Oklab.B, (float)colour.Alpha.A);

    // --- [REGIONS]

    private static Fin<PlanarFigure> ReadSubject(Grasshopper2.Types.Shapes.Region region) {
        (Seq<Error> failures, Seq<PlanarRegion> regions) = toSeq(Enumerable.Range(0, region.OuterCount))
            .Map(index => Try.lift(() => ReadRegion(region, index)).Run()).Strict().Partition();
        return failures.IsEmpty ? new PlanarFigure(region.Plane) { Regions = regions }
            : Calls.Disposed(regions.Bind(static row => Seq(row.Boundary) + row.Holes)).Return(Error.Many(failures));
    }

    private static Fin<PlanarRegion> ReadRegion(Grasshopper2.Types.Shapes.Region region, int index)
        => region.ToCurves(index) switch {
            [var boundary, .. var holes] curves => Try.lift(() => PlanarRegion.Validated(boundary, toSeq(holes))).Run()
                .MapFail(error => Calls.Disposed(toSeq(curves)).Return(error)),
            _ => Fault.Of(RhinoReason.Missing, region, index),
        };

    private static Fin<Grasshopper2.Types.Shapes.Region> WriteRegion(PlanarFigure planar, double tolerance)
        => from supported in Fault.Unless(planar.Points.IsEmpty && planar.Curves.IsEmpty, RhinoReason.Unsupported, planar)
           from valid in Fault.Unless(planar.Plane.IsValid, RhinoReason.Invalid, planar.Plane)
           let local = Transform.PlaneToPlane(planar.Plane, Plane.WorldXY)
           from coplanar in planar.Regions.Traverse(region => (Seq(region.Boundary) + region.Holes)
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

    // --- [CONVERSIONS]

    private static Fin<Transform> Matrix(Transform value)
        => value is { IsValid: true, IsAffine: true } ? value : Fault.Of(RhinoReason.Invalid, value);

    private static Fin<Field> Capable(Field field, FieldType required) => Fault.Unless(field.Type.HasFlag(required), RhinoReason.Mismatched, (field.Type, required)).Map(_ => field);
    private static Fin<SpaceMorph> Morphed(Deform deform) => Optional(deform.CreateMorph()).ToFin(Fault.Of(RhinoReason.Missing, deform));
}
