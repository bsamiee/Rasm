using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Input.Custom;

namespace Rasm.RhinoCommon.Input;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum InferenceKinds {
    None = (int)rhino_inference_flags.none,
    Ortho = (int)rhino_inference_flags.ortho,
    Tangent = (int)rhino_inference_flags.tangent,
    Perpendicular = (int)rhino_inference_flags.perpendicular,
    TangentParallel = (int)rhino_inference_flags.tangent_parallel,
    PerpendicularParallel = (int)rhino_inference_flags.perpendicular_parallel,
    Guide = (int)rhino_inference_flags.guide,
    Constraint = (int)rhino_inference_flags.constraint,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DraftingAids(ModelAidSettingsState Settings, ConstructionPlane Grid, SmartTrackSettingsState Tracking) {
    public static IO<DraftingAids> Read(RhinoViewport viewport) => IO.lift(() => Current(viewport)).OnMainThread;

    internal static DraftingAids Current(RhinoViewport viewport) => new(ModelAidSettings.GetCurrentState(), viewport.GetConstructionPlane(), SmartTrackSettings.GetCurrentState());

    internal Option<Line> Lattice(Vector3d direction) {
        bool Parallel(Plane plane) => direction.IsParallelTo(plane.XAxis) is not 0 || direction.IsParallelTo(plane.YAxis) is not 0 || direction.IsParallelTo(plane.ZAxis) is not 0;
        bool world = Parallel(Plane.WorldXY);
        return Conversions.Present(Settings.GridSnap && Grid.SnapSpacing > 0d && double.IsFinite(Grid.SnapSpacing) && (world || Parallel(Grid.Plane)),
            new Line(world ? Point3d.Origin : Grid.Plane.Origin, direction, Grid.SnapSpacing));
    }
}

public sealed record SnapReference(uint Document, Guid ObjectId, ComponentIndex Component) {
    internal rhino_object_component Lowered
        => new() {
            @object = new() { document = Document, id = ObjectId },
            component = Component,
        };

    internal static SnapReference Of(ObjRef reference) => new(Conversions.Unset(Conversions.Serial(reference.Document)), reference.ObjectId, reference.GeometryComponentIndex);

    internal static Option<SnapReference> Of(rhino_object_component component)
        => Conversions.Present(component.@object.id)
            .Map(id => new SnapReference(component.@object.document, id, component.component));
}

public sealed record PointSnap(OsnapModes Mode, OsnapModes Secondary) {
    public Option<Point3d> At { get; init; }
    public Option<Point3d> Near { get; init; }
    public Option<double> Parameter { get; init; }
    public Option<double> NearParameter { get; init; }
    public Option<SnapReference> On { get; init; }
    public Option<SnapReference> Across { get; init; }
    public Option<(SnapReference Edge, double Parameter, int Trim)> Edge { get; init; }
    public Option<int> AddedPoint { get; init; }
    public Option<Line> Locked { get; init; }
    public Option<Line> Elevator { get; init; }
    public Option<(int Point, InferenceKinds Kinds)> SmartTrack { get; init; }
    public bool ConstructionPoint { get; init; }

    // --- [READS]

    public static IO<Option<PointSnap>> Find(RhinoView view, Point3d near)
        => IO.lift(() => Fault.Unless(near.IsValid, RhinoReason.Invalid, near).Bind(_ =>
            Fault.Unless(GetPoint.Snap(view, near, out Point3d snapped, out OsnapModes mode), RhinoReason.Declined, (view.ActiveViewportID, near))
                .Map(_ => Conversions.Present(mode is not OsnapModes.None && snapped.IsValid, new PointSnap(mode, OsnapModes.None) { At = snapped })))).OnMainThread;

    internal static unsafe IO<Option<PointSnap>> Read(GetPoint getter, Point3d point, Option<ObjRef> picked = default)
        => IO.lift(() => Native.Value<rhino_snap>(getter.GetType(), snap => HostNative.rhino_snap_read((void*)Rhino.Runtime.Interop.NativeNonConstPointer(getter), snap), getter)
                .Found.Map(static found => found.Map(Raised)))
            | @catch(
                static error => error.Only(RhinoReason.Missing, RhinoReason.Unavailable),
                _ => Managed(getter, point, picked));

    private static IO<Option<PointSnap>> Managed(GetPoint getter, Point3d point, Option<ObjRef> picked)
        => (from mode in IO.lift(() => getter.OsnapEventType)
            from touched in mode is OsnapModes.None || picked.IsSome ? IO.pure(picked) : Scopes.Acquired(Calls.Maybe(() => getter.PointOnObject()))
            let parameter = mode is OsnapModes.None ? Option<double>.None : Optional<GeometryBase>(getter.PointOnCurve(out double held))
                .Map(static curve => curve is BrepEdge { Brep: { } brep } ? brep : curve).Map(owner => fun(owner.Dispose)().Return(held))
            select Conversions.Present(mode is not OsnapModes.None, new PointSnap(mode, OsnapModes.None) {
                At = Conversions.Present(point),
                Parameter = parameter,
                On = touched.Map(static reference => SnapReference.Of(reference)),
            })).Bracket();

    private static PointSnap Raised(rhino_snap seen)
        => new((OsnapModes)seen.mode, (OsnapModes)seen.secondary) {
            At = Conversions.Present(seen.point),
            Near = Conversions.Present(seen.near_point),
            Parameter = Conversions.Present(seen.parameter),
            NearParameter = Conversions.Present(seen.near_parameter),
            On = SnapReference.Of(seen.on),
            Across = SnapReference.Of(seen.across),
            Edge = SnapReference.Of(seen.edge).Map(edge => (Edge: edge, Parameter: seen.edge_parameter, Trim: seen.trim)),
            AddedPoint = Conversions.Present(seen.added_point),
            Locked = Conversions.Present(seen.tab_locked, seen.locked),
            Elevator = Conversions.Present(seen.elevating, seen.elevator),
            SmartTrack = Conversions.Present(seen.inferred, (Point: seen.smart_point, Kinds: (InferenceKinds)seen.inference)),
            ConstructionPoint = seen.construction,
        };
}
