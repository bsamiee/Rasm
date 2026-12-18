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

    public static DraftingAids Current(RhinoViewport viewport) => new(ModelAidSettings.GetCurrentState(), viewport.GetConstructionPlane(), SmartTrackSettings.GetCurrentState());

    public Option<Line> Lattice(Vector3d direction)
        => Settings.GridSnap && Grid.SnapSpacing is > 0d and < double.PositiveInfinity && direction.Length is > 0d and < double.PositiveInfinity
            ? Seq(Grid.Plane, Plane.WorldXY)
                .Find(plane => Seq(plane.XAxis, plane.YAxis, plane.ZAxis).Exists(axis => direction.IsParallelTo(axis) is not 0))
                .Map(plane => new Line(plane.Origin, plane.Origin + Grid.SnapSpacing / direction.Length * direction))
            : None;

    public Option<(Plane Plane, double Spacing)> Lattice(Plane movement)
        => Conversions.Present(Settings.GridSnap && Grid.SnapSpacing is > 0d and < double.PositiveInfinity
            && movement.ZAxis.IsParallelTo(Grid.Plane.ZAxis) is not 0, (Grid.Plane, Grid.SnapSpacing));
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
    public Option<Point3d> Resolved { get; init; }
    public Option<Point3d> Near { get; init; }
    public Option<double> Parameter { get; init; }
    public Option<double> NearParameter { get; init; }
    public Option<(double Depth, double Distance)> Metric { get; init; }
    public Option<(double Depth, double Distance)> NearMetric { get; init; }
    public Option<SnapReference> On { get; init; }
    public Option<SnapReference> Across { get; init; }
    public Option<(SnapReference Edge, double Parameter, int Trim)> Edge { get; init; }
    public Option<int> AddedPoint { get; init; }
    public Option<Line> Locked { get; init; }
    public Option<Line> Elevator { get; init; }
    public Option<(int Point, InferenceKinds Kinds)> SmartTrack { get; init; }
    public bool ConstructionPoint { get; init; }

    // --- [READS]

    public static unsafe IO<Option<PointSnap>> Find(RhinoView view, Point3d near)
        => IO.lift(() => Fault.Unless(near.IsValid, RhinoReason.Invalid, near).Bind(_ => Native.Available
            ? Native.Value<rhino_snap>(view.ActiveViewportID, snap => HostNative.rhino_snap_find(view.RuntimeSerialNumber, near, snap), view)
                .Found.Map(static found => found.Map(Raised))
                .BindFail(error => error.Only(RhinoReason.Unavailable) ? FindManaged(view, near) : error)
            : FindManaged(view, near))).OnMainThread;

    private static Option<PointSnap> FindManaged(RhinoView view, Point3d near)
        => GetPoint.Snap(view, near, out Point3d snapped, out OsnapModes mode) && mode is not OsnapModes.None && snapped.IsValid
            ? Some(new PointSnap(mode, OsnapModes.None) { At = snapped, Resolved = snapped }) : None;

    internal static unsafe IO<Option<PointSnap>> Read(GetPoint getter, Point3d point, Option<Option<ObjRef>> picked = default)
        => IO.lift(static () => Native.Available).Bind(native => native
            ? IO.lift(() => Native.Value<rhino_snap>(getter.GetType(), snap => HostNative.rhino_snap_read((void*)Rhino.Runtime.Interop.NativeNonConstPointer(getter), point, snap), getter)
                    .Found.Map(static found => found.Map(Raised)))
                | @catch(static error => error.Only(RhinoReason.Missing, RhinoReason.Unavailable), _ => Managed(getter, point, picked))
            : Managed(getter, point, picked));

    private static IO<Option<PointSnap>> Managed(GetPoint getter, Point3d point, Option<Option<ObjRef>> picked)
        => IO.lift(() => getter.OsnapEventType).Bind(mode => mode is OsnapModes.None
            ? IO.pure(Option<PointSnap>.None)
            : (from touched in picked.Map(IO.pure).IfNone(() => Scopes.Acquired(Calls.Maybe(() => getter.PointOnObject())))
               from parameter in picked.IsSome ? IO.lift(() => CurveParameter(getter)) : IO.pure(Option<double>.None)
               select Some(new PointSnap(mode, OsnapModes.None) {
                   Resolved = Conversions.Present(point),
                   Parameter = parameter,
                   On = touched.Map(static reference => SnapReference.Of(reference)),
               })).Bracket());

    private static Option<double> CurveParameter(GetPoint getter) {
        Curve? curve = getter.PointOnCurve(out double parameter);
        using GeometryBase? owner = curve is BrepEdge { Brep: { } brep } ? brep : curve;
        return owner is null ? None : Conversions.Present(parameter);
    }

    private static PointSnap Raised(rhino_snap seen)
        => new((OsnapModes)seen.mode, (OsnapModes)seen.secondary) {
            At = Conversions.Present(seen.point),
            Resolved = Conversions.Present(seen.resolved),
            Near = Conversions.Present(seen.near_point),
            Parameter = Conversions.Present(seen.parameter),
            NearParameter = Conversions.Present(seen.near_parameter),
            Metric = Measured(seen.depth, seen.distance),
            NearMetric = Measured(seen.near_depth, seen.near_distance),
            On = SnapReference.Of(seen.on),
            Across = SnapReference.Of(seen.across),
            Edge = SnapReference.Of(seen.edge).Map(edge => (Edge: edge, Parameter: seen.edge_parameter, Trim: seen.trim)),
            AddedPoint = Conversions.Present(seen.added_point),
            Locked = Conversions.Present(seen.tab_locked, seen.locked),
            Elevator = Conversions.Present(seen.elevating, seen.elevator),
            SmartTrack = Conversions.Present(seen.inferred, (Point: seen.smart_point, Kinds: (InferenceKinds)seen.inference)),
            ConstructionPoint = seen.construction,
        };

    private static Option<(double Depth, double Distance)> Measured(double depth, double distance)
        => from along in Conversions.Present(depth)
           from radial in Conversions.Present(distance)
           select (along, radial);
}
