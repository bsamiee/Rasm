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

public sealed record CageDirection(int Order, int PointCount) {
    public Seq<double> Knots { get; init; } = [];

    internal bool HasCompleteKnots => Knots.Count == (long)Order + PointCount - 2L;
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

    [SupportedOSPlatform("macos")]
    public unsafe IO<MorphControl> Create(Seq<CageLocalizer> localizers)
        => Native.Made<MorphControl>(this, Switch(
            volume: static _ => Seq<GeometryBase>(),
            curves: static curves => Seq<GeometryBase>(curves.Origin, curves.Target),
            surfaces: static surfaces => Seq<GeometryBase>(surfaces.Origin, surfaces.Target)), (_, result) => {
                Seq<Plane>[] regions = [.. localizers.Map(static localizer => localizer.Shape is LocalizerShape.Convex region ? region.Sides : Seq<Plane>())];
                Plane[] allPlanes = [.. regions.SelectMany(static region => region)];
                fixed (Plane* planes = allPlanes) {
                    nint address = (nint)planes;
                    rasm_rhino_localizer[] rows = [.. localizers.Zip(SuperEnumerable.Scan(regions, 0, static (count, region) => count + region.Count),
                    (localizer, offset) => localizer.Lower(address + (offset * sizeof(Plane))))];
                    fixed (rasm_rhino_localizer* first = rows) {
                        nint localizerAddress = (nint)first;
                        rasm_rhino_status CreateControl(rasm_rhino_control_definition definition)
                            => NativeMethods.rasm_rhino_cages_morph_control_create(&definition, (rasm_rhino_localizer*)localizerAddress, (nuint)rows.Length, (void**)result);

                        return Switch(CreateControl,
                            volume: static (create, volume) => volume.Definition.Lower(definition => create(new() { kind = rasm_rhino_control_kind.cage, geometry = new() { cage = *definition } })),
                            curves: static (create, curves) => Pair(rasm_rhino_control_kind.curves, curves.Origin, curves.Target, create),
                            surfaces: static (create, surfaces) => Pair(rasm_rhino_control_kind.surfaces, surfaces.Origin, surfaces.Target, create));
                    }
                }
            });

    private static unsafe rasm_rhino_status Pair(rasm_rhino_control_kind kind, GeometryBase origin, GeometryBase target, Func<rasm_rhino_control_definition, rasm_rhino_status> create) {
        rasm_rhino_status status = create(new() {
            kind = kind,
            geometry = new() {
                pair = new() {
                    origin = (void*)Interop.NativeGeometryConstPointer(origin),
                    target = (void*)Interop.NativeGeometryConstPointer(target),
                },
            },
        });
        GC.KeepAlive(origin);
        GC.KeepAlive(target);
        return status;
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
    public static IO<CageCapture> Capture(RhinoDoc doc, Guid control, Seq<Guid> captives)
        => Commits.Commit(doc, "Capture objects", new RedrawPolicy.Silent(), Captured(doc, control, captives)).Map(static result => result.Value).OnUiThread();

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

public sealed record CageDefinition(Seq<Point3d> Corners, CageDirection R, CageDirection S, CageDirection T) {

    // --- [STATE]

    public Seq<ControlPoint> Points { get; init; } = [];

    public bool Rational { get; init; }

    private Seq<byte> Localizers { get; init; } = [];

    public CageDefinition WithoutLocalizers() => this with { Localizers = [] };

    // --- [DOCUMENTS]

    [SupportedOSPlatform("macos")]
    public unsafe IO<Guid> Set(RhinoDoc doc, Option<Guid> replaced)
        => Native.Call<Guid>((doc.RuntimeSerialNumber, replaced), (_, placed) =>
            Lower(definition => NativeMethods.rasm_rhino_cages_cage_set(new() { document = doc.RuntimeSerialNumber, id = Conversions.Unset(replaced) }, definition, placed)));

    [SupportedOSPlatform("macos")]
    public IO<CageCapture> Edit(RhinoDoc doc, Seq<CageLocalizer> localizers, Seq<Guid> captives)
        => Commits.Commit(doc, "Edit cage", new RedrawPolicy.Silent(),
            (from active in IO.lift(() => Fault.Unless(RhinoDoc.ActiveDoc?.RuntimeSerialNumber == doc.RuntimeSerialNumber, RhinoReason.Unsupported, doc.RuntimeSerialNumber))
             from control in use(ToMorphControl(localizers))
             from id in IO.lift(Conversions.Required(Conversions.Present(doc.Objects.AddMorphControl(control))))
             from captured in CageCapture.Captured(doc, id, captives)
             from owner in IO.lift(Conversions.Required(doc.Objects.FindId(id)))
             from grips in IO.lift(() => { owner.GripsOn = true; })
             select captured).Bracket()).Map(static edited => edited.Value).OnUiThread();

    // --- [GEOMETRY]

    [SupportedOSPlatform("macos")]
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
            select Raised(dimensions, points.ToArray(), knots.ToArray()) with { Localizers = toSeq(localizers.ToArray()) }).Bracket();

    private static CageDefinition Raised(rasm_rhino_cage dimensions, double[] points, double[] knots) {
        CageDirection r = new(dimensions.order[0], dimensions.cv_count[0]);
        CageDirection s = new(dimensions.order[1], dimensions.cv_count[1]);
        CageDirection t = new(dimensions.order[2], dimensions.cv_count[2]);
        int rKnots = r.Order + r.PointCount - 2;
        int sKnots = s.Order + s.PointCount - 2;
        return new(
            LanguageExt.Seq.createRange((ReadOnlySpan<Point3d>)dimensions.box_corners),
            r with { Knots = LanguageExt.Seq.createRange(knots.AsSpan(0, rKnots)) },
            s with { Knots = LanguageExt.Seq.createRange(knots.AsSpan(rKnots, sKnots)) },
            t with { Knots = LanguageExt.Seq.createRange(knots.AsSpan(rKnots + sKnots)) }) {
            Points = LanguageExt.Seq.createRange(MemoryMarshal.Cast<double, ControlPoint>(points)),
            Rational = dimensions.rational,
        };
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
            bool completeKnots = knots.IsEmpty || (!Points.IsEmpty && R.HasCompleteKnots && S.HasCompleteKnots && T.HasCompleteKnots);
            return !completeKnots ? rasm_rhino_status.mismatched
                : Corners.Count == ((ReadOnlySpan<Point3d>)dimensions.box_corners).Length && Corners.AsSpan().TryCopyTo(definition.dimensions.box_corners)
                    ? entry(&definition)
                    : rasm_rhino_status.invalid;
        }
    }
}
