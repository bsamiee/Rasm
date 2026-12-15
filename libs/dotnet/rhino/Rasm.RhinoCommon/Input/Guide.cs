using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.DocObjects;
using Rhino.Input.Custom;
using Rhino.Runtime;
using Rhino.UI;

namespace Rasm.RhinoCommon.Input;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum GuidePermits : uint {
    None = 0U,
    ObjectSnap = (uint)rasm_rhino_drag_flags.object_snap,
    Ortho = (uint)rasm_rhino_drag_flags.ortho,
    TrackingLine = (uint)rasm_rhino_drag_flags.tracking_line,
    From = (uint)rasm_rhino_drag_flags.from,
    Tab = (uint)rasm_rhino_drag_flags.tab,
    Constraints = (uint)rasm_rhino_drag_flags.shaded_meshes << 1,
    Standard = ObjectSnap | Ortho | TrackingLine | From | Constraints | Tab,
}

public enum ElevatorMode { Off, FromPlane, Vertical }

[Flags]
public enum CurveSnapMarks { None = 0, TangentBar = 1, PerpendicularBar = 2, Arrow = 4, ReversedArrow = 8, Standard = None }

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Guide {
    public Option<GuideConstraint> Constraint { get; init; }
    public GuidePermits Permits { get; init; } = GuidePermits.Standard;
    public ElevatorMode Elevator { get; init; } = ElevatorMode.Off;
    public CursorStyle Cursor { get; init; } = CursorStyle.Default;
    public bool ProjectsSnaps { get; init; }
    public CurveSnapMarks CurveMarks { get; init; } = CurveSnapMarks.Standard;
    public Option<ObjRef> BaseObject { get; init; }
    public Option<ObjRef> Excluded { get; init; }
    public Option<BoundingBox> DrawBounds { get; init; }
    public bool DrawsShadedMeshes { get; init; }
    public Option<string> Preview { get; init; }
    public bool TimesOutAtOnce { get; init; }
    public Option<bool> SnapCursors { get; init; }
    public Option<bool> SnapsToCurves { get; init; }
    public Option<bool> RedrawsOnExit { get; init; }

    // --- [MANAGED]

    private static readonly Seq<(GuidePermits Permit, Action<GetPoint, bool> Set)> s_permits = [
        (GuidePermits.ObjectSnap, static (getter, on) => getter.PermitObjectSnap(on)),
        (GuidePermits.Ortho, static (getter, on) => getter.PermitOrthoSnap(on)),
        (GuidePermits.TrackingLine, static (getter, on) => getter.EnableDrawLineFromPoint(on)),
        (GuidePermits.From, static (getter, on) => getter.PermitFromOption(on)),
        (GuidePermits.Constraints, static (getter, on) => getter.PermitConstraintOptions(on)),
        (GuidePermits.Tab, static (getter, on) => getter.PermitTabMode(on)),
    ];

    internal IO<Unit> Applied(GetPoint getter, Option<Point3d> start)
        => from permitted in IO.lift(() => s_permits.Iter(row => row.Set(getter, Permits.HasFlag(row.Permit))))
           from settled in IO.lift(() => Settings(start).Iter(setting => setting(getter)))
           from constrained in Constraint.Filter(static held => !Offloaded(held)).Traverse(held => held.Applied(getter)).As()
           from guided in when(NativeGeometry.IsSome || BaseObject.IsSome || Excluded.IsSome || DrawBounds.IsSome || DrawsShadedMeshes || Preview.IsSome || TimesOutAtOnce || ProjectsSnaps,
               IO.lift(() => Point(getter))).As()
           select unit;

    private Seq<Action<GetPoint>> Settings(Option<Point3d> start) => [
        getter => start.Filter(_ => Permits.HasFlag(GuidePermits.TrackingLine)).Iter(point => getter.DrawLineFromPoint(point, showDistanceInStatusBar: true)),
        getter => getter.PermitElevatorMode((int)Elevator),
        getter => getter.SetCursor(Cursor),
        getter => Marked.Iter(marks => getter.EnableCurveSnapTangentBar(marks.HasFlag(CurveSnapMarks.TangentBar), drawEndPoints: false)),
        getter => Marked.Iter(marks => getter.EnableCurveSnapPerpBar(marks.HasFlag(CurveSnapMarks.PerpendicularBar), drawEndPoints: false)),
        getter => Marked.Iter(marks => getter.EnableCurveSnapArrow(
            drawDirectionArrowAtSnapPoint: (marks & (CurveSnapMarks.Arrow | CurveSnapMarks.ReversedArrow)) is not CurveSnapMarks.None,
            reverseArrow: marks.HasFlag(CurveSnapMarks.ReversedArrow))),
        getter => SnapCursors.Iter(getter.EnableObjectSnapCursors),
        getter => SnapsToCurves.Iter(getter.EnableSnapToCurves),
        getter => RedrawsOnExit.Iter(redraws => getter.EnableNoRedrawOnExit(!redraws)),
    ];

    // --- [NATIVE]

    private Option<CurveSnapMarks> Marked => Conversions.Present(CurveMarks is not CurveSnapMarks.None, CurveMarks);

    private Option<GeometryBase> NativeGeometry
        => Constraint.Filter(Offloaded).Bind(static held => held is GuideConstraint.OnGeometry { Geometry: var geometry } ? Some(geometry) : None);

    private static bool Offloaded(GuideConstraint constraint) => constraint is GuideConstraint.OnGeometry { Geometry: SubD } or GuideConstraint.OnGeometry { Offset: not 0d };

    private unsafe Fin<Unit> Point(GetPoint getter)
        => Native.Sent(Conversions.Unset(Preview), preview => {
            Option<GeometryBase> geometry = NativeGeometry;
            rasm_rhino_constraint constraint = Lowered(static _ => 0U);
            rasm_rhino_object_component start = BaseReference;
            rasm_rhino_object excluded = ExcludedObject;
            BoundingBox bounds = DrawBounds.IfNone(BoundingBox.Empty);
            return Guided(getter, new rasm_rhino_getter_guide {
                geometry = (void*)geometry.Map(Interop.NativeGeometryConstPointer).IfNone(0),
                constraint = geometry.IsSome ? &constraint : null,
                base_object = BaseObject.IsSome ? &start : null,
                excluded = Excluded.IsSome ? &excluded : null,
                draw_bounds = DrawBounds.IsSome ? &bounds : null,
                preview = preview,
                flags = Flags,
                kind = rasm_rhino_getter_kind.point,
            }, geometry.Case);
        });

    internal static unsafe Fin<Unit> Guided(GetBaseClass getter, rasm_rhino_getter_guide guide, params ReadOnlySpan<object?> held) {
        Fin<Unit> set = Native.Available
            ? HostNative.rasm_rhino_getter_guide_set((void*)Prompt.Pointer(getter), &guide).ToFin(getter.GetType(), unit)
            : Fault.Of(RhinoReason.Unavailable, getter.GetType());
        GC.KeepAlive(getter);
        GC.KeepAlive(held.ToArray());
        return set;
    }

    private rasm_rhino_guide_flags Flags
        => (ProjectsSnaps ? rasm_rhino_guide_flags.projects_snaps : rasm_rhino_guide_flags.none)
            | (DrawsShadedMeshes ? rasm_rhino_guide_flags.shaded_meshes : rasm_rhino_guide_flags.none)
            | (TimesOutAtOnce ? rasm_rhino_guide_flags.immediate_timeout : rasm_rhino_guide_flags.none)
            | (Constraint.Exists(static held => held is GuideConstraint.OnConstructionPlane { ThroughBase: true }) ? rasm_rhino_guide_flags.through_base : rasm_rhino_guide_flags.none)
            | (Constraint.Exists(static held => held is GuideConstraint.OnGeometry { PicksOffGeometry: true }) ? rasm_rhino_guide_flags.off_object : rasm_rhino_guide_flags.none);

    // --- [DRAGS]

    internal rasm_rhino_drag_flags DragFlags
        => (rasm_rhino_drag_flags)(Permits & ~GuidePermits.Constraints)
            | (CurveMarks is not CurveSnapMarks.None ? rasm_rhino_drag_flags.curve_marks : rasm_rhino_drag_flags.none)
            | (DrawBounds.IsSome ? rasm_rhino_drag_flags.draw_bounds : rasm_rhino_drag_flags.none)
            | (DrawsShadedMeshes ? rasm_rhino_drag_flags.shaded_meshes : rasm_rhino_drag_flags.none)
            | (ProjectsSnaps ? rasm_rhino_drag_flags.projects_snaps : rasm_rhino_drag_flags.none)
            | (Constraint.Exists(static held => held is GuideConstraint.OnConstructionPlane { ThroughBase: true }) ? rasm_rhino_drag_flags.through_base : rasm_rhino_drag_flags.none)
            | (Constraint.Exists(static held => held is GuideConstraint.OnGeometry { PicksOffGeometry: true }) ? rasm_rhino_drag_flags.off_object : rasm_rhino_drag_flags.none);

    internal rasm_rhino_object_component BaseReference => BaseObject.Map(static held => SnapReference.Of(held).Lowered).IfNone(default(rasm_rhino_object_component));

    internal rasm_rhino_object ExcludedObject => Excluded.Map(static held => SnapReference.Of(held).Lowered.@object).IfNone(default(rasm_rhino_object));

    internal rasm_rhino_constraint Lowered(Func<GeometryBase, uint> register)
        => Constraint.Map(held => held.Lowered(register)).IfNone(new rasm_rhino_constraint { kind = rasm_rhino_constraint_kind.none });
}

public closed record GuideConstraint {
    public sealed record OnSegment(Point3d From, Point3d To) : GuideConstraint;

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

    public sealed record OnConstructionPlane(bool ThroughBase) : GuideConstraint;

    public sealed record OnTargetPlane : GuideConstraint;

    public sealed record OnVirtualPlane(Plane Plane) : GuideConstraint;

    internal IO<Unit> Applied(GetPoint getter)
        => this switch {
            OnSegment { From: var from, To: var to } => Products.Accepted(() => getter.Constrain(from, to)),
            OnLine { Line: var line } => Products.Accepted(() => getter.Constrain(line)),
            OnArc { Arc: var arc } => Products.Accepted(() => getter.Constrain(arc)),
            OnCircle { Circle: var circle } => Products.Accepted(() => getter.Constrain(circle)),
            OnPlane { Plane: var plane, Elevator: var elevator } => Products.Accepted(() => getter.Constrain(plane, elevator)),
            OnSphere { Sphere: var sphere } => Products.Accepted(() => getter.Constrain(sphere)),
            OnCylinder { Cylinder: var cylinder } => Products.Accepted(() => getter.Constrain(cylinder)),
            OnGeometry { Geometry: Curve curve } held => Products.Accepted(() => getter.Constrain(curve, held.PicksOffGeometry)),
            OnGeometry { Geometry: Brep brep } held => Products.Accepted(() => getter.Constrain(brep, Conversions.Unset(held.WireDensity), Conversions.Unset(held.Face), held.PicksOffGeometry)),
            OnGeometry { Geometry: Surface surface } held => Products.Accepted(() => getter.Constrain(surface, held.PicksOffGeometry)),
            OnGeometry { Geometry: Mesh mesh } held => Products.Accepted(() => getter.Constrain(mesh, held.PicksOffGeometry)),
            OnGeometry { Geometry: var other } => IO.fail<Unit>(Fault.Of(RhinoReason.Mismatched, other.ObjectType)),
            OnConstructionPlane { ThroughBase: var through } => Products.Accepted(() => getter.ConstrainToConstructionPlane(through)),
            OnTargetPlane => IO.lift(getter.ConstrainToTargetPlane),
            OnVirtualPlane { Plane: var plane } => Products.Accepted(() => getter.ConstrainToVirtualCPlaneIntersection(plane)),
        };

    internal rasm_rhino_constraint Lowered(Func<GeometryBase, uint> register)
        => this switch {
            OnSegment { From: var from, To: var to } => new() { kind = rasm_rhino_constraint_kind.line, data = new() { line = new Line(from, to) } },
            OnLine { Line: var line } => new() { kind = rasm_rhino_constraint_kind.line, data = new() { line = line } },
            OnArc { Arc: var arc } => new() { kind = rasm_rhino_constraint_kind.arc, data = new() { arc = arc } },
            OnCircle { Circle: var circle } => new() { kind = rasm_rhino_constraint_kind.circle, data = new() { circle = circle } },
            OnPlane { Plane: var plane } => new() { kind = rasm_rhino_constraint_kind.plane, data = new() { plane = plane } },
            OnSphere { Sphere: var sphere } => new() { kind = rasm_rhino_constraint_kind.sphere, data = new() { sphere = sphere } },
            OnCylinder { Cylinder: var cylinder } => new() { kind = rasm_rhino_constraint_kind.cylinder, data = new() { cylinder = cylinder } },
            OnGeometry held => new() {
                kind = rasm_rhino_constraint_kind.geometry,
                data = new() { geometry = register(held.Geometry) },
                offset = held.Offset,
                wire_density = Conversions.Unset(held.WireDensity),
                face = Conversions.Unset(held.Face),
            },
            OnConstructionPlane => new() { kind = rasm_rhino_constraint_kind.construction_plane },
            OnTargetPlane => new() { kind = rasm_rhino_constraint_kind.target_plane },
            OnVirtualPlane { Plane: var plane } => new() { kind = rasm_rhino_constraint_kind.virtual_plane, data = new() { plane = plane } },
        };
}
