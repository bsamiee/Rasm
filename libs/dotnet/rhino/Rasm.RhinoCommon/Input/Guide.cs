using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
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
    Standard = ObjectSnap | Ortho | TrackingLine | From | Constraints | Tab,
}

public enum ElevatorMode { Off, FromPlane, Vertical }

[Flags]
public enum CurveSnapMarks { None = 0, TangentBar = 1, PerpendicularBar = 1 << 1, Arrow = 1 << 2, ReversedArrow = 1 << 3 }

public sealed record Guide {
    private static readonly Seq<(GuidePermits Permit, Action<GetPoint, bool> Set, rhino_drag_flags Drag)> s_permits = [
        (GuidePermits.ObjectSnap, static (getter, on) => getter.PermitObjectSnap(on), rhino_drag_flags.object_snap),
        (GuidePermits.Ortho, static (getter, on) => getter.PermitOrthoSnap(on), rhino_drag_flags.ortho),
        (GuidePermits.TrackingLine, static (getter, on) => getter.EnableDrawLineFromPoint(on), rhino_drag_flags.tracking_line),
        (GuidePermits.From, static (getter, on) => getter.PermitFromOption(on), rhino_drag_flags.from),
        (GuidePermits.Constraints, static (getter, on) => getter.PermitConstraintOptions(on), rhino_drag_flags.none),
        (GuidePermits.Tab, static (getter, on) => getter.PermitTabMode(on), rhino_drag_flags.tab),
    ];

    public Option<GuideConstraint> Constraint { get; init; }
    public GuidePermits Permits { get; init; } = GuidePermits.Standard;
    public ElevatorMode Elevator { get; init; } = ElevatorMode.Off;
    public CursorStyle Cursor { get; init; } = CursorStyle.Default;
    public bool ProjectsSnaps { get; init; }
    public CurveSnapMarks CurveMarks { get; init; }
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
        => Constraint.Bind(held => held switch {
            GuideConstraint.OnConstructionPlane or GuideConstraint.OnTargetPlane => viewport.Bind(port =>
                Conversions.Present(getter.GetPlanarConstraint(ref port, out Plane plane) && plane.IsValid, plane with { Origin = at })),
            _ => held.Frame(at),
        });

    internal IO<Unit> Applied(GetPoint getter, Option<Point3d> start)
        => from configured in IO.lift(() => {
            s_permits.Iter(row => row.Set(getter, Permits.HasFlag(row.Permit)));
            start.Filter(_ => Permits.HasFlag(GuidePermits.TrackingLine)).Iter(point => getter.DrawLineFromPoint(point, showDistanceInStatusBar: true));
            getter.PermitElevatorMode((int)Elevator);
            getter.SetCursor(Cursor);
            Conversions.Present(CurveMarks is not CurveSnapMarks.None, CurveMarks).Iter(marks => {
                getter.EnableCurveSnapTangentBar(marks.HasFlag(CurveSnapMarks.TangentBar), drawEndPoints: false);
                getter.EnableCurveSnapPerpBar(marks.HasFlag(CurveSnapMarks.PerpendicularBar), drawEndPoints: false);
                getter.EnableCurveSnapArrow((marks & (CurveSnapMarks.Arrow | CurveSnapMarks.ReversedArrow)) is not CurveSnapMarks.None,
                    reverseArrow: marks.HasFlag(CurveSnapMarks.ReversedArrow));
            });
            SnapCursors.Iter(getter.EnableObjectSnapCursors);
            SnapsToCurves.Iter(getter.EnableSnapToCurves);
            RedrawsOnExit.Iter(redraws => getter.EnableNoRedrawOnExit(!redraws));
        })
           let native = Constraint.Filter(held => held is GuideConstraint.OnGeometry { Geometry: SubD }
               or GuideConstraint.OnGeometry { Offset: not 0d } or GuideConstraint.OnGeometry { Geometry: BrepFace, WireDensity.IsSome: true }
               || (ProjectsSnaps && held is GuideConstraint.OnConstructionPlane))
           from constrained in Constraint.Filter(_ => native.IsNone).Traverse(held => held.Applied(getter)).As()
           from guided in when(native.IsSome || BaseObject.IsSome || Excluded.IsSome || DrawBounds.IsSome || DrawsShadedMeshes || Preview.IsSome || TimesOutAtOnce || ProjectsSnaps,
               IO.lift(() => Point(getter, native))).As()
           select unit;

    private unsafe Fin<Unit> Point(GetPoint getter, Option<GuideConstraint> native)
        => Native.Sent(Conversions.Unset(Preview), preview => {
            Option<GeometryBase> geometry = native.Bind(static held => held is GuideConstraint.OnGeometry shape ? Some(shape.Geometry) : None);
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

    internal rhino_guide Lowered(Func<GeometryBase, uint> register)
        => new() {
            constraint = Constraint.Map(held => held.Lowered(register)).IfNone(default(rhino_constraint)),
            draw_bounds = DrawBounds.IfNone(default(BoundingBox)),
            base_object = BaseObject.Map(static held => SnapReference.Of(held).Lowered).IfNone(default(rhino_object_component)),
            excluded = Excluded.Map(static held => SnapReference.Of(held).Lowered.@object).IfNone(default(rhino_object)),
            elevator = (int)Elevator,
            flags = (Constraint.Exists(static held => held is GuideConstraint.OnConstructionPlane { ThroughBase: true }) ? rhino_guide_flags.through_base : rhino_guide_flags.none)
                | (Constraint.Exists(static held => held is GuideConstraint.OnGeometry { PicksOffGeometry: true }) ? rhino_guide_flags.off_object : rhino_guide_flags.none)
                | (ProjectsSnaps ? rhino_guide_flags.projects_snaps : rhino_guide_flags.none)
                | (DrawBounds.IsSome ? rhino_guide_flags.draw_bounds : rhino_guide_flags.none)
                | (DrawsShadedMeshes ? rhino_guide_flags.shaded_meshes : rhino_guide_flags.none),
        };

    internal rhino_drag_flags DragFlags
        => s_permits.Filter(row => Permits.HasFlag(row.Permit))
            .Fold(CurveMarks is CurveSnapMarks.None ? rhino_drag_flags.none : rhino_drag_flags.curve_marks, static (flags, row) => flags | row.Drag);
}

public closed record GuideConstraint {
    public sealed record OnLine(Line Line) : GuideConstraint;

    public sealed record OnArc(Arc Arc) : GuideConstraint;

    public sealed record OnCircle(Circle Circle) : GuideConstraint;

    public sealed record OnPlane(Plane Plane) : GuideConstraint {
        public bool Elevator { get; init; }
    }

    public sealed record OnSphere(Sphere Sphere) : GuideConstraint;

    public sealed record OnCylinder(Cylinder Cylinder) : GuideConstraint;

    public sealed record OnGeometry(GeometryBase Geometry) : GuideConstraint {
        public bool PicksOffGeometry { get; init; }
        public Option<int> WireDensity { get; init; }
        public Option<int> Face { get; init; }
        public double Offset { get; init; }
    }

    public sealed record OnConstructionPlane : GuideConstraint {
        public bool ThroughBase { get; init; } = true;
    }

    public sealed record OnTargetPlane : GuideConstraint;

    public sealed record OnVirtualPlane(Plane Plane) : GuideConstraint;

    internal Option<Plane> Frame(Point3d at)
        => (this switch {
            OnGeometry { Geometry: Brep brep, Face: { IsSome: true } face } => face.Filter(index => index < brep.Faces.Count)
                .Bind(index => FaceHit.Framed(index < 0 ? brep : brep.Faces[index], at)),
            OnGeometry { Geometry: var geometry } => FaceHit.Framed(geometry, at),
            OnPlane { Plane: var plane } => Some(plane),
            OnVirtualPlane { Plane: var plane } => Some(plane),
            OnArc { Arc: var arc } => Some(arc.Plane),
            OnCircle { Circle: var circle } => Some(circle.Plane),
            OnSphere { Sphere: var sphere } => Some(new Plane(at, at - sphere.Center)),
            OnLine { Line: var line } => Some(new Plane(at, line.Direction)),
            OnCylinder { Cylinder: var cylinder } => Some(new Plane(at, at - new Line(cylinder.Center, cylinder.Axis).ClosestPoint(at, limitToFiniteSegment: false))),
            OnConstructionPlane or OnTargetPlane => None,
        }).Filter(static frame => frame.IsValid).Map(frame => frame with { Origin = at });

    internal IO<Unit> Applied(GetPoint getter)
        => this switch {
            OnLine { Line: var line } => Calls.Accepted(() => getter.Constrain(line)),
            OnArc { Arc: var arc } => Calls.Accepted(() => getter.Constrain(arc)),
            OnCircle { Circle: var circle } => Calls.Accepted(() => getter.Constrain(circle)),
            OnPlane { Plane: var plane, Elevator: var elevator } => Calls.Accepted(() => getter.Constrain(plane, elevator)),
            OnSphere { Sphere: var sphere } => Calls.Accepted(() => getter.Constrain(sphere)),
            OnCylinder { Cylinder: var cylinder } => Calls.Accepted(() => getter.Constrain(cylinder)),
            OnGeometry { Geometry: Curve curve } held => Calls.Accepted(() => getter.Constrain(curve, held.PicksOffGeometry)),
            OnGeometry { Geometry: Brep brep, Face: var face } when face.Exists(index => index >= brep.Faces.Count) => IO.fail<Unit>(Fault.Of(RhinoReason.OutOfRange, face)),
            OnGeometry { Geometry: Brep brep } held
                => Calls.Accepted(() => getter.Constrain(brep, Conversions.Unset(held.WireDensity), Conversions.Unset(held.Face), held.PicksOffGeometry)),
            OnGeometry { Geometry: Surface surface } held => Calls.Accepted(() => getter.Constrain(surface, held.PicksOffGeometry)),
            OnGeometry { Geometry: Mesh mesh } held => Calls.Accepted(() => getter.Constrain(mesh, held.PicksOffGeometry)),
            OnGeometry { Geometry: var other } => IO.fail<Unit>(Fault.Of(RhinoReason.Mismatched, other.ObjectType)),
            OnConstructionPlane { ThroughBase: var through } => Calls.Accepted(() => getter.ConstrainToConstructionPlane(through)),
            OnTargetPlane => IO.lift(getter.ConstrainToTargetPlane),
            OnVirtualPlane { Plane: var plane } => Calls.Accepted(() => getter.ConstrainToVirtualCPlaneIntersection(plane)),
        };

    internal rhino_constraint Lowered(Func<GeometryBase, uint> register)
        => this switch {
            OnLine { Line: var line } => new() { kind = rhino_constraint_kind.line, data = new() { line = line } },
            OnArc { Arc: var arc } => new() { kind = rhino_constraint_kind.arc, data = new() { arc = arc } },
            OnCircle { Circle: var circle } => new() { kind = rhino_constraint_kind.circle, data = new() { circle = circle } },
            OnPlane { Plane: var plane } => new() { kind = rhino_constraint_kind.plane, data = new() { plane = plane } },
            OnSphere { Sphere: var sphere } => new() { kind = rhino_constraint_kind.sphere, data = new() { sphere = sphere } },
            OnCylinder { Cylinder: var cylinder } => new() { kind = rhino_constraint_kind.cylinder, data = new() { cylinder = cylinder } },
            OnGeometry held => new() {
                kind = rhino_constraint_kind.geometry,
                data = new() { geometry = register(held.Geometry) },
                offset = held.Offset,
                wire_density = Conversions.Unset(held.WireDensity),
                face = Conversions.Unset(held.Face),
            },
            OnConstructionPlane => new() { kind = rhino_constraint_kind.construction_plane },
            OnTargetPlane => new() { kind = rhino_constraint_kind.target_plane },
            OnVirtualPlane { Plane: var plane } => new() { kind = rhino_constraint_kind.virtual_plane, data = new() { plane = plane } },
        };
}
