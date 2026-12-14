using System.Runtime.Versioning;
using Rhino.ApplicationSettings;
using Rhino.DocObjects;
using Rhino.Input.Custom;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum DragPermits {
    None = 0,
    ObjectSnap = (int)rasm_rhino_drag_flags.object_snap,
    Ortho = (int)rasm_rhino_drag_flags.ortho,
    TrackingLine = (int)rasm_rhino_drag_flags.tracking_line,
    From = (int)rasm_rhino_drag_flags.from,
    Tab = (int)rasm_rhino_drag_flags.tab,
    CurveMarks = (int)rasm_rhino_drag_flags.curve_marks,
    OffObject = (int)rasm_rhino_drag_flags.off_object,
    Standard = ObjectSnap | Ortho | TrackingLine,
}

[Flags]
public enum SmartTrackKind {
    None = 0,
    Ortho = 1,
    Tangent = 1 << 1,
    Perpendicular = 1 << 2,
    ParallelThroughTangent = 1 << 3,
    ParallelThroughPerpendicular = 1 << 4,
}

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record DragConstraint {
    public sealed record OnLine(Line Line) : DragConstraint;

    public sealed record OnArc(Arc Arc) : DragConstraint;

    public sealed record OnCircle(Circle Circle) : DragConstraint;

    public sealed record OnPlane(Plane Plane) : DragConstraint;

    public sealed record OnSphere(Sphere Sphere) : DragConstraint;

    public sealed record OnCylinder(Cylinder Cylinder) : DragConstraint;

    public sealed record OnGeometry(GeometryBase Geometry) : DragConstraint {
        public Option<int> WireDensity { get; init; }
        public Option<int> Face { get; init; }
        public double Offset { get; init; }
    }

    public sealed record OnConstructionPlane(bool ThroughBase) : DragConstraint {
        public bool ProjectsSnaps { get; init; }
    }

    public sealed record OnTargetPlane : DragConstraint;

    public sealed record OnVirtualPlane(Plane Plane) : DragConstraint;
}

public sealed record PointGuide {
    public Option<DragConstraint> Constraint { get; init; }
    public Option<ObjRef> BaseObject { get; init; }
    public Option<ObjRef> Excluded { get; init; }
    public Option<BoundingBox> DrawBounds { get; init; }
    public bool DrawsShadedMeshes { get; init; }
    public DragPermits Permits { get; init; } = DragPermits.Standard;
    public int Elevator { get; init; }

    internal rasm_rhino_drag_flags Flags
        => (rasm_rhino_drag_flags)Permits |
        (DrawBounds.IsSome ? rasm_rhino_drag_flags.draw_bounds : default) |
        (DrawsShadedMeshes ? rasm_rhino_drag_flags.shaded_meshes : default) |
        Constraint.Bind(static held => Optional(held as DragConstraint.OnConstructionPlane)).Map(static plane =>
            (plane.ThroughBase ? rasm_rhino_drag_flags.through_base : default) | (plane.ProjectsSnaps ? rasm_rhino_drag_flags.projects_snaps : default)).IfNone(default(rasm_rhino_drag_flags));

    internal rasm_rhino_point_reference BaseReference
        => BaseObject.Map(static held => new rasm_rhino_point_reference {
            target = Target(held),
            component_kind = (int)held.GeometryComponentIndex.ComponentIndexType,
            component_index = held.GeometryComponentIndex.Index,
        }).IfNone(default(rasm_rhino_point_reference));

    internal rasm_rhino_object ExcludedObject => Excluded.Map(Target).IfNone(default(rasm_rhino_object));

    private static rasm_rhino_object Target(ObjRef reference)
        => new() { document = Optional(reference.Document).Map(static doc => doc.RuntimeSerialNumber).IfNone(0u), id = reference.ObjectId };

    internal rasm_rhino_constraint LowerConstraint(Func<GeometryBase, uint> registerGeometry)
        => Constraint.Map(constraint => constraint.Switch(
            registerGeometry,
            onLine: static (_, held) => new rasm_rhino_constraint { kind = rasm_rhino_constraint_kind.line, data = new() { line = held.Line } },
            onArc: static (_, held) => new rasm_rhino_constraint { kind = rasm_rhino_constraint_kind.arc, data = new() { arc = held.Arc } },
            onCircle: static (_, held) => new rasm_rhino_constraint { kind = rasm_rhino_constraint_kind.circle, data = new() { circle = held.Circle } },
            onPlane: static (_, held) => new rasm_rhino_constraint { kind = rasm_rhino_constraint_kind.plane, data = new() { plane = held.Plane } },
            onSphere: static (_, held) => new rasm_rhino_constraint { kind = rasm_rhino_constraint_kind.sphere, data = new() { sphere = held.Sphere } },
            onCylinder: static (_, held) => new rasm_rhino_constraint { kind = rasm_rhino_constraint_kind.cylinder, data = new() { cylinder = held.Cylinder } },
            onGeometry: static (register, held) => new rasm_rhino_constraint {
                kind = rasm_rhino_constraint_kind.geometry,
                data = new() { geometry = register(held.Geometry) },
                offset = held.Offset,
                wire_density = Conversions.Unset(held.WireDensity),
                face = Conversions.Unset(held.Face),
            },
            onConstructionPlane: static (_, _) => new rasm_rhino_constraint { kind = rasm_rhino_constraint_kind.construction_plane },
            onTargetPlane: static (_, _) => new rasm_rhino_constraint { kind = rasm_rhino_constraint_kind.target_plane },
            onVirtualPlane: static (_, held) => new rasm_rhino_constraint { kind = rasm_rhino_constraint_kind.virtual_plane, data = new() { plane = held.Plane } }))
            .IfNone(new rasm_rhino_constraint { kind = rasm_rhino_constraint_kind.none });

    [SupportedOSPlatform("macos27.0")]
    internal unsafe IO<Unit> Configure(GetPoint getter, Option<Point3d> start, Option<double> distance)
        => Native.Call<Unit>(this, (_, _) => {
            Option<GeometryBase> geometry = Constraint.Bind(static held => Optional(held as DragConstraint.OnGeometry)).Map(static held => held.Geometry);
            rasm_rhino_point_guide guide = new() {
                geometry = (void*)geometry.Map(Interop.NativeGeometryConstPointer).IfNone(0),
                constraint = LowerConstraint(static _ => 0u),
                base_object = BaseReference,
                excluded = ExcludedObject,
                draw_bounds = DrawBounds.IfNone(default(BoundingBox)),
                @base = start.IfNone(default(Point3d)),
                distance = distance.IfNone(0d),
                flags = Flags,
                elevator = Elevator,
                has_base = start.IsSome,
                has_distance = distance.IsSome,
            };
            rasm_rhino_status status = NativeMethods.rasm_rhino_input_point_guide((void*)Interop.NativeNonConstPointer(getter), &guide);
            GC.KeepAlive(getter);
            GC.KeepAlive(geometry);
            return status;
        });
}

public sealed record SnapReference(uint Document, Guid ObjectId, ComponentIndex Component);

public sealed record PointSnap(OsnapModes Mode, OsnapModes Secondary) {
    public Option<Point3d> At { get; init; }
    public Option<Point3d> Near { get; init; }
    public Option<double> Parameter { get; init; }
    public Option<double> NearParameter { get; init; }
    public Option<SnapReference> On { get; init; }
    public Option<SnapReference> Across { get; init; }
    public Option<int> AddedPoint { get; init; }
    public Option<Line> Locked { get; init; }
    public Option<(int Index, SmartTrackKind Kind)> SmartTrack { get; init; }
    public bool ConstructionPoint { get; init; }

    internal static IO<Option<PointSnap>> Read(GetPoint getter, Point3d point)
        => IO.lift(Fin<Option<PointSnap>> () => OperatingSystem.IsMacOSVersionAtLeast(27) && Session.Native is Fin<NativeSession>.Succ { Value: var session }
            ? ReadNative(session, getter, point)
            : ReadManaged(getter, point));

    private static Option<PointSnap> ReadManaged(GetPoint getter, Point3d point)
        => getter.OsnapEventType switch {
            OsnapModes.None => None,
            var mode => Some(new PointSnap(mode, OsnapModes.None) { At = Conversions.Present(point) }),
        };

    [SupportedOSPlatform("macos27.0")]
    private static unsafe Fin<Option<PointSnap>> ReadNative(NativeSession session, GetPoint getter, Point3d point)
        => session.Invoke<rasm_rhino_snap, Option<PointSnap>>((_, found) => {
            try {
                return NativeMethods.rasm_rhino_input_snap_read((void*)Interop.NativeNonConstPointer(getter), found);
            } finally {
                GC.KeepAlive(getter);
            }
        }, (status, snap) => status switch {
            rasm_rhino_status.declined => Option<PointSnap>.None,
            rasm_rhino_status.missing => ReadManaged(getter, point),
            _ => status.ToFin(getter.GetType(), snap).Map(static seen => Some(new PointSnap((OsnapModes)seen.mode, (OsnapModes)seen.secondary) {
                At = Conversions.Present(seen.point),
                Near = Conversions.Present(seen.near_point),
                Parameter = Conversions.Present(seen.parameter),
                NearParameter = Conversions.Present(seen.near_parameter),
                On = Reference(seen.on),
                Across = Reference(seen.across),
                AddedPoint = Conversions.Present(seen.added_point >= 0, seen.added_point),
                Locked = Conversions.Present(seen.tab_locked, seen.locked),
                SmartTrack = Conversions.Present(seen.inferred, (seen.smart_point, (SmartTrackKind)seen.smart_kind)),
                ConstructionPoint = seen.construction,
            })),
        });

    private static Option<SnapReference> Reference(rasm_rhino_point_reference value)
        => Conversions.Present(value.target.id)
            .Map(id => new SnapReference(value.target.document, id, new ComponentIndex((ComponentIndexType)value.component_kind, value.component_index)));
}
