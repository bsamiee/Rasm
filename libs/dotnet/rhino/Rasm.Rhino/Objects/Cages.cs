using System.Runtime.Versioning;
using Rasm.Rhino.Document;
using Rhino;
using Rhino.Runtime;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.Rhino.Objects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CageDirection(int Order, int PointCount);

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record LocalizerShape {
    public sealed record Control : LocalizerShape;

    public sealed record Sphere(Point3d Center) : LocalizerShape;

    public sealed record Cylinder(Line Axis) : LocalizerShape;

    public sealed record Box(BoundingBox Bounds) : LocalizerShape;

    public sealed record Plane(Point3d Origin, Vector3d Normal) : LocalizerShape;
}

public sealed record CageLocalizer(LocalizerShape Shape, double SupportDistance, double FalloffDistance) {
    internal RasmRhinoLocalizer Lowered =>
        Shape.Switch<(RasmRhinoLocalizerKind Kind, RasmRhinoLocalizerShape Shape)>(
            control: static _ => (RasmRhinoLocalizerKind.Control, default),
            sphere: static sphere => (RasmRhinoLocalizerKind.Sphere, new RasmRhinoLocalizerShape { center = sphere.Center }),
            cylinder: static cylinder => (RasmRhinoLocalizerKind.Cylinder, new RasmRhinoLocalizerShape { axis = cylinder.Axis }),
            box: static box => (RasmRhinoLocalizerKind.Box, new RasmRhinoLocalizerShape { box = box.Bounds }),
            plane: static plane => (RasmRhinoLocalizerKind.Plane, new RasmRhinoLocalizerShape { plane = new(plane.Origin, plane.Normal) })) switch {
                var (kind, shape) => new RasmRhinoLocalizer { kind = kind, support_distance = SupportDistance, falloff_distance = FalloffDistance, shape = shape },
            };
}

public sealed record CageCapture(Guid Control, Seq<Guid> Captives) {
    [SupportedOSPlatform("macos27.0")]
    public static IO<Option<CageCapture>> Of(RhinoDoc doc, Guid id) => Captured(doc, id, []);

    [SupportedOSPlatform("macos27.0")]
    public static IO<CageCapture> Capture(RhinoDoc doc, Guid control, Seq<Guid> captives) =>
        Captured(doc, control, captives).Bind(found => IO.lift(found.ToFin(Fault.Of(RhinoReason.Declined, (control, captives)))));

    [SupportedOSPlatform("macos27.0")]
    private static unsafe IO<Option<CageCapture>> Captured(RhinoDoc doc, Guid id, Seq<Guid> joining) =>
        (from joined in use(() => new SimpleArrayGuid(joining))
         from held in use(static () => new SimpleArrayGuid())
         from control in Native.Find<Guid>(id, (_, found) => NativeMethods.rasm_rhino_cages_captives_capture(
             new RasmRhinoObject { document = doc.RuntimeSerialNumber, id = id }, (void*)joined.ConstPointer(), (void*)held.NonConstPointer(), found))
         select control.Map(found => new CageCapture(found, toSeq(held.ToArray())))).Bracket();
}

public sealed record CageDefinition(Seq<Point3d> Corners, CageDirection R, CageDirection S, CageDirection T) {

    // --- [DOCUMENTS]

    [SupportedOSPlatform("macos27.0")]
    public unsafe IO<Guid> Set(RhinoDoc doc, Option<Guid> replaced) =>
        from lowered in IO.lift(Lower)
        from id in Native.Call<Guid>((doc.RuntimeSerialNumber, replaced), (_, placed) =>
            NativeMethods.rasm_rhino_cages_cage_set(new RasmRhinoObject { document = doc.RuntimeSerialNumber, id = Conversions.Unset(replaced) }, lowered, placed))
        select id;

    [SupportedOSPlatform("macos27.0")]
    public IO<CageCapture> Edit(RhinoDoc doc, Seq<CageLocalizer> localizers, Seq<Guid> captives) =>
        from edited in Commits.Commit(doc, "Edit cage", new RedrawPolicy.Silent(),
            (from control in use(ToMorphControl(localizers))
             from id in IO.lift(Conversions.Required(Conversions.Present(doc.Objects.AddMorphControl(control))))
             from captured in CageCapture.Capture(doc, id, captives)
             from owner in IO.lift(Conversions.Required(doc.Objects.FindId(id)))
             from grips in IO.lift(() => { owner.GripsOn = true; })
             select captured).Bracket())
        select edited.Value;

    // --- [CONTROLS]

    [SupportedOSPlatform("macos27.0")]
    public unsafe IO<MorphControl> ToMorphControl(Seq<CageLocalizer> localizers) =>
        from lowered in IO.lift(Lower)
        from control in Native.Made<MorphControl>(this, (_, made) => {
            RasmRhinoLocalizer[] rows = [.. localizers.Map(static localizer => localizer.Lowered)];
            fixed (RasmRhinoLocalizer* first = rows)
                return NativeMethods.rasm_rhino_cages_morph_control_create(lowered, first, (nuint)rows.Length, (void**)made);
        })
        select control;

    // --- [LOWERING]

    internal static CageDefinition Raised(RasmRhinoCage cage) =>
        new(toSeq(((ReadOnlySpan<Point3d>)cage.box_corners).ToArray()), new(cage.order[0], cage.cv_count[0]), new(cage.order[1], cage.cv_count[1]), new(cage.order[2], cage.cv_count[2]));

    private Fin<RasmRhinoCage> Lower() {
        RasmRhinoCage cage = default;
        (cage.order[0], cage.order[1], cage.order[2]) = (R.Order, S.Order, T.Order);
        (cage.cv_count[0], cage.cv_count[1], cage.cv_count[2]) = (R.PointCount, S.PointCount, T.PointCount);
        return Corners.AsSpan().TryCopyTo(cage.box_corners) && Corners.Count == ((ReadOnlySpan<Point3d>)cage.box_corners).Length ? cage : Fault.Of(RhinoReason.Invalid, Corners.Count);
    }
}

public sealed record CageState(CageDefinition Definition, Seq<ControlPoint> Points) {
    [SupportedOSPlatform("macos27.0")]
    public static unsafe IO<CageState> Read(GeometryBase cage) =>
        (from points in use(static () => new SimpleArrayPoint3d())
         from weights in use(static () => new SimpleArrayDouble())
         from definition in Native.Call<RasmRhinoCage>(cage.ObjectType, (_, read) => {
             RasmRhinoStatus status = NativeMethods.rasm_rhino_cages_cage_read((void*)Interop.NativeGeometryConstPointer(cage), read, (void*)points.NonConstPointer(), (void*)weights.NonConstPointer());
             GC.KeepAlive(cage);
             return status;
         })
         select new CageState(
             CageDefinition.Raised(definition),
             toSeq(points.ToArray().Zip(weights.ToArray(), static (location, weight) => new ControlPoint(location, weight))).Strict())).Bracket();
}
