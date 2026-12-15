using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Input.Custom;

namespace Rasm.RhinoCommon.Input;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum InferenceKinds : uint {
    None = (uint)rasm_rhino_inference_flags.none,
    Ortho = (uint)rasm_rhino_inference_flags.ortho,
    Tangent = (uint)rasm_rhino_inference_flags.tangent,
    Perpendicular = (uint)rasm_rhino_inference_flags.perpendicular,
    TangentParallel = (uint)rasm_rhino_inference_flags.tangent_parallel,
    PerpendicularParallel = (uint)rasm_rhino_inference_flags.perpendicular_parallel,
    Guide = (uint)rasm_rhino_inference_flags.guide,
    Constraint = (uint)rasm_rhino_inference_flags.constraint,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SnapReference(uint Document, Guid ObjectId, ComponentIndex Component) {
    internal rasm_rhino_object_component Lowered
        => new() {
            @object = new() { document = Document, id = ObjectId },
            component = new() { type = (int)Component.ComponentIndexType, index = Component.Index },
        };

    internal static SnapReference Of(ObjRef reference)
        => new(Conversions.Unset(Conversions.Serial(reference.Document)), reference.ObjectId, reference.GeometryComponentIndex);

    internal static Option<SnapReference> Of(rasm_rhino_object_component component)
        => Conversions.Present(component.@object.id)
            .Map(id => new SnapReference(component.@object.document, id, new ComponentIndex((ComponentIndexType)component.component.type, component.component.index)));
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
        => IO.lift(() => (Found: GetPoint.Snap(view, near, out Point3d snapped, out OsnapModes mode), Snapped: snapped, Mode: mode))
            .Bind(found => IO.lift(Fault.Unless(found.Found, RhinoReason.Declined, (view.ActiveViewportID, near))
                .Map(_ => Conversions.Present(found.Mode is not OsnapModes.None, new PointSnap(found.Mode, OsnapModes.None) { At = found.Snapped }))));

    internal static unsafe IO<Option<PointSnap>> Read(GetPoint getter, Point3d point)
        => Native.Available
            ? IO.lift(() => Native.Value<rasm_rhino_snap>(getter.GetType(), snap => HostNative.rasm_rhino_snap_read((void*)Prompt.Pointer(getter), snap), getter)
                    .Found.Map(static found => found.Map(Raised)))
                | @catch(static error => error.Filter<Fault<RhinoReason>>().Head is Fault<RhinoReason> fault && fault.Reason.Exists(static reason => reason == RhinoReason.Missing),
                    _ => Managed(getter, point))
            : Managed(getter, point);

    private static IO<Option<PointSnap>> Managed(GetPoint getter, Point3d point)
        => (from mode in IO.lift(() => getter.OsnapEventType)
            from on in Products.Acquired(Products.Maybe(() => getter.PointOnObject()))
            from parameter in IO.lift(() => Optional(getter.PointOnCurve(out double held)).Map(_ => held))
            select Conversions.Present(mode is not OsnapModes.None, new PointSnap(mode, OsnapModes.None) {
                At = Conversions.Present(point),
                Parameter = parameter,
                On = on.Map(static reference => SnapReference.Of(reference)),
            })).Bracket();

private static PointSnap Raised(rasm_rhino_snap seen)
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
