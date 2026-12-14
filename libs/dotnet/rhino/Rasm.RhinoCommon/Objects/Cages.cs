using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Document;
using Rhino;
using Rhino.Runtime;
using Rhino.Runtime.InteropWrappers;
using SuperLinq;

namespace Rasm.RhinoCommon.Objects;

// --- [MODELS] --------------------------------------------------------------------------

public enum CageAxis { R = 0, S = 1, T = 2 }

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class CageDirection {
    public int Order { get; }
    public int PointCount { get; }
    public Seq<double> Knots { get; }

    public static Fin<CageDirection> Validated(int order, int pointCount, Seq<double> knots = default)
        => (Fault.Unless(order >= 2, RhinoReason.OutOfRange, (nameof(Order), order)),
            Fault.Unless(pointCount >= order, RhinoReason.OutOfRange, (nameof(PointCount), pointCount)),
            Fault.Unless(knots.IsEmpty || knots.Count == (long)order + pointCount - 2L, RhinoReason.Mismatched, (nameof(Knots), knots.Count)))
            .Apply((_, _, _) => new CageDirection(order, pointCount, knots)).As();
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record LocalizerShape {
    public sealed record Control : LocalizerShape;

    public sealed record Sphere(Point3d Center) : LocalizerShape;

    public sealed record Cylinder(Line Axis) : LocalizerShape;

    public sealed record Box(BoundingBox Bounds) : LocalizerShape;

    public sealed record HalfSpace(Point3d Origin, Vector3d Normal) : LocalizerShape;

    public sealed record Convex(Seq<Plane> Sides) : LocalizerShape;
}

public sealed record CageLocalizer(LocalizerShape Shape, double SupportDistance, double FalloffDistance) {
    internal unsafe rasm_rhino_localizer Lower(nint convexStart) {
        (rasm_rhino_localizer_kind kind, rasm_rhino_localizer_shape shape) = Shape.Switch<nint, (rasm_rhino_localizer_kind Kind, rasm_rhino_localizer_shape Shape)>(
             convexStart,
             control: static (_, _) => (rasm_rhino_localizer_kind.control, default),
             sphere: static (_, sphere) => (rasm_rhino_localizer_kind.sphere, new() { center = sphere.Center }),
             cylinder: static (_, cylinder) => (rasm_rhino_localizer_kind.cylinder, new() { axis = cylinder.Axis }),
             box: static (_, box) => (rasm_rhino_localizer_kind.box, new() { box = box.Bounds }),
             halfSpace: static (_, plane) => (rasm_rhino_localizer_kind.plane, new() { plane = new(plane.Origin, plane.Normal) }),
             convex: static (start, convex) => (rasm_rhino_localizer_kind.convex, new() { convex = new() { planes = (Plane*)start, count = (nuint)convex.Sides.Count } }));
        return new() { kind = kind, support_distance = SupportDistance, falloff_distance = FalloffDistance, shape = shape };
    }
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record CageControl {
    public sealed record Volume(CageDefinition Definition) : CageControl;

    public sealed record Curves(NurbsCurve Origin, NurbsCurve Target) : CageControl;

    public sealed record Surfaces(Surface Origin, Surface Target) : CageControl;

    public IO<MorphControl> Create(Seq<CageLocalizer> localizers)
        => this is Curves curves && localizers.IsEmpty ? Products.Acquired(Products.Of(() => new MorphControl(curves.Origin, curves.Target)))
            : Native.Available ? Shaped(localizers)
            : IO.fail<MorphControl>(Fault.Of(RhinoReason.Unsupported, this));

    [SupportedOSPlatform("macos")]
    private unsafe IO<MorphControl> Shaped(Seq<CageLocalizer> localizers) {
        (rasm_rhino_control_kind kind, Seq<GeometryBase> pair) = Switch<(rasm_rhino_control_kind, Seq<GeometryBase>)>(
            volume: static _ => (rasm_rhino_control_kind.cage, []),
            curves: static curves => (rasm_rhino_control_kind.curves, [curves.Origin, curves.Target]),
            surfaces: static surfaces => (rasm_rhino_control_kind.surfaces, [surfaces.Origin, surfaces.Target]));
        return Native.Made<MorphControl>(this, pair, (_, result) => {
            Seq<Seq<Plane>> regions = localizers.Map(static localizer => localizer.Shape is LocalizerShape.Convex region ? region.Sides : Seq<Plane>()).Strict();
            Plane[] sides = [.. regions.Flatten()];
            fixed (Plane* planes = sides) {
                rasm_rhino_localizer[] rows = [.. localizers.Zip(
                    SuperEnumerable.Scan(regions, (nint)planes, static (start, region) => start + region.Count * sizeof(Plane)), static (localizer, start) => localizer.Lower(start))];
                fixed (rasm_rhino_localizer* first = rows) {
                    nint held = (nint)first;
                    rasm_rhino_status Created(rasm_rhino_control_geometry geometry) {
                        rasm_rhino_control_definition definition = new() { kind = kind, geometry = geometry };
                        return NativeMethods.rasm_rhino_cages_morph_control_create(&definition, (rasm_rhino_localizer*)held, (nuint)rows.Length, (void**)result);
                    }

                    return this is Volume volume
                        ? volume.Definition.Lower(cage => Created(new() { cage = *cage }))
                        : Created(new() { pair = new() { origin = (void*)Interop.NativeGeometryConstPointer(pair[0]), target = (void*)Interop.NativeGeometryConstPointer(pair[1]) } });
                }
            }
        });
    }
}

public sealed record CageCapture(Guid Control, Seq<Guid> Captives) {
    [SupportedOSPlatform("macos")]
    public static unsafe IO<Option<CageCapture>> Of(RhinoDoc doc, Guid id)
        => (from held in use(static () => new SimpleArrayGuid())
            from control in Native.Find<Guid>(id, (_, found) => NativeMethods.rasm_rhino_cages_captives_read(
                new() { document = doc.RuntimeSerialNumber, id = id }, (void*)held.NonConstPointer(), found))
            select control.Map(found => new CageCapture(found, toSeq(held.ToArray())))).Bracket();

    [SupportedOSPlatform("macos")]
    public static IO<Committed<CageCapture>> Capture(RhinoDoc doc, Guid control, Seq<Guid> captives)
        => Commits.Commit(doc, "Capture objects", new RedrawPolicy.Silent(), Captured(doc, control, captives)).OnUiThread();

    [SupportedOSPlatform("macos")]
    public static IO<Unit> ReleaseInActiveDocument(RhinoDoc doc, Guid captive)
        => Native.Call<Unit>((doc.RuntimeSerialNumber, captive), (_, _) => NativeMethods.rasm_rhino_cages_captive_release(new() { document = doc.RuntimeSerialNumber, id = captive }));

    [SupportedOSPlatform("macos")]
    internal static unsafe IO<CageCapture> Captured(RhinoDoc doc, Guid controlId, Seq<Guid> joining)
        => (from joined in use(() => new SimpleArrayGuid(joining))
            from held in use(static () => new SimpleArrayGuid())
            from control in Native.Call<Guid>(controlId, (_, found) => NativeMethods.rasm_rhino_cages_captives_capture(
                new() { document = doc.RuntimeSerialNumber, id = controlId }, (void*)joined.ConstPointer(), (void*)held.NonConstPointer(), found))
            select new CageCapture(control, toSeq(held.ToArray()))).Bracket();
}

public sealed record CageDefinition {
    private const int CornerCount = 8;

    // --- [STATE]

    private CageDefinition(Seq<Point3d> corners, CageDirection r, CageDirection s, CageDirection t, Seq<ControlPoint> points, bool rational)
        => (Corners, R, S, T, Points, Rational) = (corners, r, s, t, points, rational);

    public Seq<Point3d> Corners { get; }

    public CageDirection R { get; }

    public CageDirection S { get; }

    public CageDirection T { get; }

    public Seq<ControlPoint> Points { get; }

    public bool Rational { get; }

    private Seq<byte> Localizers { get; init; } = [];

    public static Fin<CageDefinition> Validated(Seq<Point3d> corners, CageDirection r, CageDirection s, CageDirection t, Seq<ControlPoint> points = default, bool rational = false)
        => (Fault.Unless(corners.Count is CornerCount, RhinoReason.Mismatched, (nameof(Corners), corners.Count)),
            Products.Each(corners, static (corner, index) => Fault.Unless(corner.IsValid, RhinoReason.Invalid, corner, index)),
            Fault.Unless(points.IsEmpty || points.Count == (long)r.PointCount * s.PointCount * t.PointCount, RhinoReason.Mismatched, (nameof(Points), points.Count)),
            Knotted(points, Seq(r, s, t)))
            .Apply((_, _, _, _) => new CageDefinition(corners, r, s, t, points, rational)).As();

    private static Fin<Unit> Knotted(Seq<ControlPoint> points, Seq<CageDirection> directions)
        => directions.ForAll(static direction => direction.Knots.IsEmpty)
            ? unit
            : Products.Each(directions, (direction, index) => Fault.Unless(!points.IsEmpty && !direction.Knots.IsEmpty, RhinoReason.Mismatched, ((CageAxis)index, nameof(CageDirection.Knots))))
                .Map(static _ => unit);

    public CageDefinition WithoutLocalizers() => this with { Localizers = [] };

    // --- [DOCUMENTS]

    [SupportedOSPlatform("macos")]
    public unsafe IO<Guid> Set(RhinoDoc doc, Option<Guid> replaced)
        => Native.Call<Guid>((doc.RuntimeSerialNumber, replaced), (_, placed) =>
            Lower(definition => NativeMethods.rasm_rhino_cages_cage_set(new() { document = doc.RuntimeSerialNumber, id = Conversions.Unset(replaced) }, definition, placed)));

    [SupportedOSPlatform("macos")]
    public IO<Committed<CageCapture>> Edit(RhinoDoc doc, Seq<CageLocalizer> localizers, Seq<Guid> captives)
        => Commits.Commit(doc, "Edit cage", new RedrawPolicy.Silent(),
            (from active in IO.lift(() => Fault.Unless(RhinoDoc.ActiveDoc?.RuntimeSerialNumber == doc.RuntimeSerialNumber, RhinoReason.Unsupported, doc.RuntimeSerialNumber))
             from control in use(ToMorphControl(localizers))
             from id in IO.lift(Conversions.Required(Conversions.Present(doc.Objects.AddMorphControl(control))))
             from captured in CageCapture.Captured(doc, id, captives)
             from owner in IO.lift(Conversions.Required(doc.Objects.FindId(id)))
             from grips in IO.lift(() => { owner.GripsOn = true; })
             select captured).Bracket()).OnUiThread();

    // --- [GEOMETRY]

    public IO<MorphControl> ToMorphControl(Seq<CageLocalizer> localizers) => new CageControl.Volume(this).Create(localizers);

    [SupportedOSPlatform("macos")]
    public static unsafe IO<CageDefinition> Read(GeometryBase cage)
        => ReadLattice(cage,
            (read, points, knots, localizers) => NativeMethods.rasm_rhino_cages_cage_read((void*)Interop.NativeGeometryConstPointer(cage), read, points, knots, localizers),
            Seq(cage));

    [SupportedOSPlatform("macos")]
    public unsafe IO<CageDefinition> Refine(CageAxis axis, double knot, int multiplicity = 1)
        => ReadLattice(this, (read, points, knots, _) =>
            Lower(definition => NativeMethods.rasm_rhino_cages_cage_refine(definition, (int)axis, knot, multiplicity, read, points, knots)))
            .Map(refined => refined with { Localizers = Localizers });

    [SupportedOSPlatform("macos")]
    public unsafe IO<NurbsSurface> IsoSurface(CageAxis axis, double parameter)
        => Native.Made<NurbsSurface>(this, [], (_, surface) =>
            Lower(definition => NativeMethods.rasm_rhino_cages_cage_surface_read(definition, (int)axis, parameter, (void**)surface)));

    // --- [MARSHALING]

    internal delegate rasm_rhino_status WithDefinition(rasm_rhino_cage_definition* definition);

    private delegate rasm_rhino_status ReadDefinition(rasm_rhino_cage* definition, void* coordinates, void* knots, void* localizers);

    [SupportedOSPlatform("macos")]
    private static unsafe IO<CageDefinition> ReadLattice(object subject, ReadDefinition read, Seq<GeometryBase> sources = default)
        => (from points in use(static () => new SimpleArrayDouble())
            from knots in use(static () => new SimpleArrayDouble())
            from localizers in use(static () => new SimpleArrayByte())
            from dimensions in Native.WithGeometry(sources, () => Native.Invoke<rasm_rhino_cage>(subject, (_, found) =>
                read(found, (void*)points.NonConstPointer(), (void*)knots.NonConstPointer(), (void*)localizers.NonConstPointer())))
            from raised in IO.lift(() => Raised(dimensions, points.ToArray(), knots.ToArray()))
            select raised with { Localizers = toSeq(localizers.ToArray()) }).Bracket();

    private static Fin<CageDefinition> Raised(rasm_rhino_cage dimensions, double[] points, double[] knots) {
        int s = dimensions.order[0] + dimensions.cv_count[0] - 2;
        int t = s + dimensions.order[1] + dimensions.cv_count[1] - 2;
        return (CageDirection.Validated(dimensions.order[0], dimensions.cv_count[0], toSeq(knots[..s])),
                CageDirection.Validated(dimensions.order[1], dimensions.cv_count[1], toSeq(knots[s..t])),
                CageDirection.Validated(dimensions.order[2], dimensions.cv_count[2], toSeq(knots[t..])))
            .Apply((first, second, third) => (R: first, S: second, T: third)).As()
            .Bind(axes => Validated(
                toSeq(((ReadOnlySpan<Point3d>)dimensions.box_corners).ToArray()), axes.R, axes.S, axes.T,
                toSeq(MemoryMarshal.Cast<double, ControlPoint>(points).ToArray()), dimensions.rational));
    }

    internal unsafe rasm_rhino_status Lower(WithDefinition entry) {
        rasm_rhino_cage dimensions = default;
        (dimensions.order[0], dimensions.order[1], dimensions.order[2]) = (R.Order, S.Order, T.Order);
        (dimensions.cv_count[0], dimensions.cv_count[1], dimensions.cv_count[2]) = (R.PointCount, S.PointCount, T.PointCount);
        dimensions.rational = Rational;
        ReadOnlySpan<double> coordinates = MemoryMarshal.Cast<ControlPoint, double>(Points.AsSpan());
        ReadOnlySpan<double> knots = [.. R.Knots, .. S.Knots, .. T.Knots];
        fixed (double* first = coordinates)
        fixed (double* parameters = knots)
        fixed (byte* archive = Localizers.AsSpan()) {
            rasm_rhino_cage_definition definition = new() {
                dimensions = dimensions,
                homogeneous_points = first,
                coordinate_count = (nuint)coordinates.Length,
                knots = parameters,
                knot_count = (nuint)knots.Length,
                localizers = archive,
                localizer_size = (nuint)Localizers.Count,
            };
            Corners.AsSpan().CopyTo(definition.dimensions.box_corners);
            return entry(&definition);
        }
    }
}
