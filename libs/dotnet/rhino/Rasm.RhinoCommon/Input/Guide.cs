using System.ComponentModel;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Input.Custom;
using Rhino.Runtime;
using Rhino.UI;

namespace Rasm.RhinoCommon.Input;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum GuidePermits {
    None = 0,
    ObjectSnap = 1,
    Ortho = 1 << 1,
    TrackingLine = 1 << 2,
    From = 1 << 3,
    Constraints = 1 << 4,
    Tab = 1 << 5,
    CurveSnapTangentBar = 1 << 6,
    CurveSnapPerpendicularBar = 1 << 7,
    CurveSnapArrow = 1 << 8,
    CurveSnapReversedArrow = 1 << 9,
    Standard = ObjectSnap | Ortho | TrackingLine | From | Constraints | Tab,
    CurveSnapMarks = CurveSnapTangentBar | CurveSnapPerpendicularBar | CurveSnapArrow | CurveSnapReversedArrow,
}

public enum ElevatorMode { Off, FromPlane, Vertical }

[Description("Where a point may land and what draws it there, for a prompt as for a handle")]
public sealed record Guide {
    private static readonly Seq<(GuidePermits Permit, Action<GetPoint, bool> Set)> s_permits = [
        (GuidePermits.ObjectSnap, static (getter, on) => getter.PermitObjectSnap(on)),
        (GuidePermits.Ortho, static (getter, on) => getter.PermitOrthoSnap(on)),
        (GuidePermits.TrackingLine, static (getter, on) => getter.EnableDrawLineFromPoint(on)),
        (GuidePermits.From, static (getter, on) => getter.PermitFromOption(on)),
        (GuidePermits.Constraints, static (getter, on) => getter.PermitConstraintOptions(on)),
        (GuidePermits.Tab, static (getter, on) => getter.PermitTabMode(on)),
    ];

    private static readonly Seq<(GuidePermits Mark, Action<GetPoint, bool> Set)> s_marks = [
        (GuidePermits.CurveSnapTangentBar, static (getter, on) => getter.EnableCurveSnapTangentBar(on, drawEndPoints: false)),
        (GuidePermits.CurveSnapPerpendicularBar, static (getter, on) => getter.EnableCurveSnapPerpBar(on, drawEndPoints: false)),
    ];

    public Option<GuideConstraint> Constraint { get; init; }

    [Description("Aids the person can use, and the marks drawn where a point snaps to a curve")]
    public GuidePermits Permits { get; init; } = GuidePermits.Standard;

    public ElevatorMode Elevator { get; init; } = ElevatorMode.Off;
    public CursorStyle Cursor { get; init; } = CursorStyle.Default;
    public bool ProjectsSnaps { get; init; }
    public Option<ObjRef> BaseObject { get; init; }
    public Option<ObjRef> Excluded { get; init; }
    public Option<BoundingBox> DrawBounds { get; init; }
    public bool DrawsShadedMeshes { get; init; }
    public Option<string> Preview { get; init; }
    public bool TimesOutAtOnce { get; init; }
    public Option<bool> SnapCursors { get; init; }
    public Option<bool> SnapsToCurves { get; init; }
    public Option<bool> RedrawsOnExit { get; init; }

    // --- [GETTERS]

    internal Option<Plane> Frame(GetPoint getter, Option<RhinoViewport> viewport, Point3d at)
        => Constraint.Bind(held => held is ViewPlane { Crossed.IsNone: true }
            ? viewport.Bind(port => Conversions.Present(getter.GetPlanarConstraint(ref port, out Plane plane) && plane.IsValid, plane with { Origin = at }))
            : held.Frame(at));

    internal IO<Unit> Applied(GetPoint getter, Option<Point3d> start)
        => from configured in IO.lift(() => {
            s_permits.Iter(row => row.Set(getter, Permits.HasFlag(row.Permit)));
            start.Filter(_ => Permits.HasFlag(GuidePermits.TrackingLine)).Iter(point => getter.DrawLineFromPoint(point, showDistanceInStatusBar: true));
            getter.PermitElevatorMode((int)Elevator);
            getter.SetCursor(Cursor);
            Conversions.Present((Permits & GuidePermits.CurveSnapMarks) is not GuidePermits.None, Permits).Iter(marks => {
                s_marks.Iter(row => row.Set(getter, marks.HasFlag(row.Mark)));
                getter.EnableCurveSnapArrow((marks & (GuidePermits.CurveSnapArrow | GuidePermits.CurveSnapReversedArrow)) is not GuidePermits.None,
                    reverseArrow: marks.HasFlag(GuidePermits.CurveSnapReversedArrow));
            });
            SnapCursors.Iter(getter.EnableObjectSnapCursors);
            SnapsToCurves.Iter(getter.EnableSnapToCurves);
            RedrawsOnExit.Iter(redraws => getter.EnableNoRedrawOnExit(!redraws));
        })
           let native = Constraint.Filter(held => held is GuideGeometry { Geometry: SubD } or GuideGeometry { Offset: not 0d }
               or GuideGeometry { Geometry: BrepFace, WireDensity.IsSome: true } || (ProjectsSnaps && held is ViewPlane { Kind: rhino_constraint_kind.construction_plane }))
           from constrained in Constraint.Filter(_ => native.IsNone).Traverse(held => held.Applied(getter, Elevator is not ElevatorMode.Off)).As()
           from guided in when(native.IsSome || BaseObject.IsSome || Excluded.IsSome || DrawBounds.IsSome || DrawsShadedMeshes || Preview.IsSome || TimesOutAtOnce || ProjectsSnaps,
               IO.lift(() => Point(getter, native))).As()
           select unit;

    private unsafe Fin<Unit> Point(GetPoint getter, Option<GuideConstraint> native)
        => Native.Sent(Conversions.Unset(Preview), preview => {
            Option<GeometryBase> geometry = native.Bind(static held => held is GuideGeometry shape ? Some(shape.Geometry) : None);
            rhino_guide guide = (this with { Constraint = native }).Lowered(static _ => 0U);
            return Configured(getter, new rhino_getter_settings {
                guide = &guide,
                geometry = (ON_Geometry*)geometry.Map(Interop.NativeGeometryConstPointer).IfNone(0),
                preview = preview,
                flags = TimesOutAtOnce ? rhino_getter_flags.immediate_timeout : rhino_getter_flags.none,
            }, geometry.ToSeq());
        });

    internal static unsafe Fin<Unit> Configured(GetBaseClass getter, rhino_getter_settings settings, params Seq<GeometryBase> held) {
        Fin<Unit> set = Native.Available
            ? HostNative.rhino_getter_configure((CRhinoGet*)Prompt.Pointer(getter), &settings).ToFin(getter.GetType(), unit)
            : Fault.Of(RhinoReason.Unavailable, getter.GetType());
        GC.KeepAlive(getter);
        GC.KeepAlive(held);
        return set;
    }

    // --- [LOWERING]

    public rhino_guide Lowered(Func<GeometryBase, uint> register)
        => new() {
            constraint = Constraint.Map(held => held.Lowered(register)).IfNone(default(rhino_constraint)),
            draw_bounds = DrawBounds.IfNone(default(BoundingBox)),
            base_object = BaseObject.Map(static held => ObjectReference.Of(held).Lowered).IfNone(default(rhino_object_component)),
            excluded = Excluded.Map(static held => ObjectReference.Of(held).Lowered.@object).IfNone(default(rhino_object)),
            elevator = (int)Elevator,
            flags = (Constraint.Exists(static held => held is ViewPlane { ThroughBase: true }) ? rhino_guide_flags.through_base : rhino_guide_flags.none)
                | (Constraint.Exists(static held => held is GuideGeometry { PicksOffGeometry: true }) ? rhino_guide_flags.off_object : rhino_guide_flags.none)
                | (ProjectsSnaps ? rhino_guide_flags.projects_snaps : rhino_guide_flags.none)
                | (DrawBounds.IsSome ? rhino_guide_flags.draw_bounds : rhino_guide_flags.none)
                | (DrawsShadedMeshes ? rhino_guide_flags.shaded_meshes : rhino_guide_flags.none),
        };
}

[Description("What a point stays on. A plane also lets it rise along its normal where the guide has an elevator")]
public readonly union GuideConstraint(Line, Arc, Circle, Plane, Sphere, Cylinder, GuideGeometry, ViewPlane) {
    internal Option<Plane> Frame(Point3d at)
        => (this switch {
            GuideGeometry { Geometry: Brep brep, Face: { IsSome: true } face } => face.Filter(index => index < brep.Faces.Count)
                .Bind(index => FaceHit.Framed(index < 0 ? brep : brep.Faces[index], at)),
            GuideGeometry { Geometry: var geometry } => FaceHit.Framed(geometry, at),
            Plane plane => Some(plane),
            Arc arc => Some(arc.Plane),
            Circle circle => Some(circle.Plane),
            Sphere sphere => Some(new Plane(at, at - sphere.Center)),
            Line line => Some(new Plane(at, line.Direction)),
            Cylinder cylinder => Some(new Plane(at, at - new Line(cylinder.Center, cylinder.Axis).ClosestPoint(at, limitToFiniteSegment: false))),
            ViewPlane { Crossed: var plane } => plane,
            null => None,
        }).Filter(static frame => frame.IsValid).Map(frame => frame with { Origin = at });

    internal IO<Unit> Applied(GetPoint getter, bool elevator)
        => this switch {
            Line line => Calls.Accepted(() => getter.Constrain(line)),
            Arc arc => Calls.Accepted(() => getter.Constrain(arc)),
            Circle circle => Calls.Accepted(() => getter.Constrain(circle)),
            Plane plane => Calls.Accepted(() => getter.Constrain(plane, elevator)),
            Sphere sphere => Calls.Accepted(() => getter.Constrain(sphere)),
            Cylinder cylinder => Calls.Accepted(() => getter.Constrain(cylinder)),
            GuideGeometry { Geometry: Curve curve } held => Calls.Accepted(() => getter.Constrain(curve, held.PicksOffGeometry)),
            GuideGeometry { Geometry: Brep brep, Face: var face } when face.Exists(index => index >= brep.Faces.Count) => IO.fail<Unit>(Fault.Of(RhinoReason.OutOfRange, face)),
            GuideGeometry { Geometry: Brep brep } held
                => Calls.Accepted(() => getter.Constrain(brep, Conversions.Unset(held.WireDensity), Conversions.Unset(held.Face), held.PicksOffGeometry)),
            GuideGeometry { Geometry: Surface surface } held => Calls.Accepted(() => getter.Constrain(surface, held.PicksOffGeometry)),
            GuideGeometry { Geometry: Mesh mesh } held => Calls.Accepted(() => getter.Constrain(mesh, held.PicksOffGeometry)),
            GuideGeometry { Geometry: var other } => IO.fail<Unit>(Fault.Of(RhinoReason.Mismatched, other.ObjectType)),
            ViewPlane { Kind: rhino_constraint_kind.target_plane } => IO.lift(getter.ConstrainToTargetPlane),
            ViewPlane { Crossed: { IsSome: true } crossed } => crossed.Traverse(plane => Calls.Accepted(() => getter.ConstrainToVirtualCPlaneIntersection(plane))).As().Map(static _ => unit),
            ViewPlane { ThroughBase: var through } => Calls.Accepted(() => getter.ConstrainToConstructionPlane(through)),
            null => unitIO,
        };

    internal rhino_constraint Lowered(Func<GeometryBase, uint> register)
        => this switch {
            Line line => new() { kind = rhino_constraint_kind.line, data = new() { line = line } },
            Arc arc => new() { kind = rhino_constraint_kind.arc, data = new() { arc = arc } },
            Circle circle => new() { kind = rhino_constraint_kind.circle, data = new() { circle = circle } },
            Plane plane => new() { kind = rhino_constraint_kind.plane, data = new() { plane = plane } },
            Sphere sphere => new() { kind = rhino_constraint_kind.sphere, data = new() { sphere = sphere } },
            Cylinder cylinder => new() { kind = rhino_constraint_kind.cylinder, data = new() { cylinder = cylinder } },
            GuideGeometry held => new() {
                kind = rhino_constraint_kind.geometry,
                data = new() { geometry = register(held.Geometry) },
                offset = held.Offset,
                wire_density = Conversions.Unset(held.WireDensity),
                face = Conversions.Unset(held.Face),
            },
            ViewPlane { Kind: var kind, Crossed: var plane } => new() { kind = kind, data = new() { plane = plane.IfNone(default(Plane)) } },
            null => default,
        };
}

[Description("A curve, surface, polysurface, mesh or SubD a point stays on, or keeps a distance from")]
public sealed record GuideGeometry(GeometryBase Geometry) {
    public bool PicksOffGeometry { get; init; }
    public Option<int> WireDensity { get; init; }
    public Option<int> Face { get; init; }
    public double Offset { get; init; }
}

[Description("A plane the view under the pointer decides")]
public sealed record ViewPlane {
    internal rhino_constraint_kind Kind { get; }
    internal Option<Plane> Crossed { get; }
    internal bool ThroughBase { get; }

    private ViewPlane(rhino_constraint_kind kind, Option<Plane> crossed = default, bool throughBase = false) => (Kind, Crossed, ThroughBase) = (kind, crossed, throughBase);

    [Description("Through the target of the view, facing it")]
    public static ViewPlane Target { get; } = new(rhino_constraint_kind.target_plane);

    [Description("The construction plane, at the height of the base point where there is one")]
    public static ViewPlane Construction(bool throughBase = true) => new(rhino_constraint_kind.construction_plane, throughBase: throughBase);

    [Description("Where a plane crosses the construction plane laid through its origin")]
    public static ViewPlane Crossing(Plane plane) => new(rhino_constraint_kind.virtual_plane, plane);
}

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

[Description("The grid of a view and whether a person snaps to it")]
public sealed record DraftingAids(ModelAidSettingsState Settings, ConstructionPlane Grid) {
    public static DraftingAids Current(RhinoViewport viewport) => new(ModelAidSettings.GetCurrentState(), viewport.GetConstructionPlane());

    public Option<Line> Lattice(Vector3d direction)
        => Settings.GridSnap && Grid.SnapSpacing is > 0d and < double.PositiveInfinity && direction.Unitize()
            ? Seq(Grid.Plane, Plane.WorldXY)
                .Find(plane => Seq(plane.XAxis, plane.YAxis, plane.ZAxis).Exists(axis => direction.IsParallelTo(axis) is not 0))
                .Map(plane => new Line(plane.Origin, Grid.SnapSpacing * direction))
            : None;

    public Option<(Plane Plane, double Spacing)> Lattice(Plane movement)
        => Conversions.Present(Settings.GridSnap && Grid.SnapSpacing is > 0d and < double.PositiveInfinity
            && movement.ZAxis.IsParallelTo(Grid.Plane.ZAxis) is not 0, (Grid.Plane, Grid.SnapSpacing));
}

[Description("An object, or a part of one, named without holding it")]
public sealed record ObjectReference(Guid ObjectId, Option<ComponentIndex> Component = default) {
    public Option<uint> Document { get; init; }

    [Description("The object as it stood, which any change to it replaces")]
    public Option<uint> RuntimeSerial { get; init; }

    public static ObjectReference Of(ObjRef reference)
        => new(reference.ObjectId, Conversions.Present(reference.GeometryComponentIndex)) {
            Document = Conversions.Serial(reference.Document), RuntimeSerial = Conversions.Present(reference.RuntimeSerialNumber),
        };

    internal static Option<ObjectReference> Of(rhino_object_component component)
        => Conversions.Present(component.@object.id)
            .Map(id => new ObjectReference(id, Conversions.Present(component.component)) { Document = component.@object.document });

    internal rhino_object_component Lowered
        => new() { @object = new() { document = Conversions.Unset(Document), id = ObjectId }, component = Conversions.Unset(Component) };
}

public sealed record PointSnap(OsnapModes Mode, OsnapModes Secondary) {
    public Option<Point3d> At { get; init; }
    public Option<Point3d> Resolved { get; init; }
    public Option<Point3d> Near { get; init; }
    public Option<double> Parameter { get; init; }
    public Option<double> NearParameter { get; init; }
    public Option<(double Depth, double Distance)> Metric { get; init; }
    public Option<(double Depth, double Distance)> NearMetric { get; init; }
    public Option<ObjectReference> On { get; init; }
    public Option<ObjectReference> Across { get; init; }
    public Option<(ObjectReference Edge, double Parameter, int Trim)> Edge { get; init; }
    public Option<int> AddedPoint { get; init; }
    public Option<Line> Locked { get; init; }
    public Option<Line> Elevator { get; init; }
    public Option<(int Point, InferenceKinds Kinds)> SmartTrack { get; init; }
    public bool ConstructionPoint { get; init; }

    public static unsafe IO<Option<PointSnap>> Find(RhinoView view, Point3d near)
        => IO.lift(() => Fault.Unless(near.IsValid, RhinoReason.Invalid, near).Bind(_ => Native.Available
            ? Native.Value<rhino_snap>(view.ActiveViewportID, snap => HostNative.rhino_snap_read(getter: null, view.RuntimeSerialNumber, near, snap), view)
                .Found.Map(static found => found.Map(Raised))
                .BindFail(error => error.Only(RhinoReason.Unavailable) ? FindManaged(view, near) : error)
            : FindManaged(view, near))).OnMainThread;

    private static Option<PointSnap> FindManaged(RhinoView view, Point3d near)
        => GetPoint.Snap(view, near, out Point3d snapped, out OsnapModes mode) && mode is not OsnapModes.None && snapped.IsValid
            ? Some(new PointSnap(mode, OsnapModes.None) { At = snapped, Resolved = snapped }) : None;

    internal static unsafe IO<Option<PointSnap>> Read(GetPoint getter, Point3d point, Option<Option<ObjRef>> picked = default)
        => IO.lift(static () => Native.Available).Bind(native => native
            ? IO.lift(() => Native.Value<rhino_snap>(getter.GetType(), snap => HostNative.rhino_snap_read((CRhinoGetPoint*)Rhino.Runtime.Interop.NativeNonConstPointer(getter), view: 0, point, snap), getter)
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
                   On = touched.Map(static reference => ObjectReference.Of(reference)),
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
            On = ObjectReference.Of(seen.on),
            Across = ObjectReference.Of(seen.across),
            Edge = ObjectReference.Of(seen.edge).Map(edge => (Edge: edge, Parameter: seen.edge_parameter, Trim: seen.trim)),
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
