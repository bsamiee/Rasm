using System.Runtime.Versioning;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.DocObjects;
using Rhino.Input.Custom;
using Rhino.Runtime;
using UnitsNet;

namespace Rasm.RhinoCommon.Commands;

// --- [MODELS] --------------------------------------------------------------------------

// --- [GUIDES]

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

public sealed record DragPermits {
    public bool ObjectSnap { get; init; } = true;
    public bool Ortho { get; init; } = true;
    public bool TrackingLine { get; init; } = true;
    public bool From { get; init; }
    public bool Tab { get; init; }
    public bool CurveMarks { get; init; }
    public bool OffObject { get; init; }
    public int Elevator { get; init; }
}

public sealed record PointGuide {
    public Option<DragConstraint> Constraint { get; init; }
    public Option<ObjRef> BaseObject { get; init; }
    public Option<ObjRef> Excluded { get; init; }
    public Option<BoundingBox> DrawBounds { get; init; }
    public bool DrawsShadedMeshes { get; init; }
    public DragPermits Permits { get; init; } = new();

    private Option<T> Constrained<T>() where T : DragConstraint => Constraint.Bind(static held => Optional(held as T));

    internal rasm_rhino_drag_flags Flags
        => (Permits.ObjectSnap ? rasm_rhino_drag_flags.object_snap : default) |
        (Permits.Ortho ? rasm_rhino_drag_flags.ortho : default) |
        (Permits.TrackingLine ? rasm_rhino_drag_flags.tracking_line : default) |
        (Permits.From ? rasm_rhino_drag_flags.from : default) |
        (Permits.Tab ? rasm_rhino_drag_flags.tab : default) |
        (Permits.CurveMarks ? rasm_rhino_drag_flags.curve_marks : default) |
        (Permits.OffObject ? rasm_rhino_drag_flags.off_object : default) |
        (DrawBounds.IsSome ? rasm_rhino_drag_flags.draw_bounds : default) |
        (DrawsShadedMeshes ? rasm_rhino_drag_flags.shaded_meshes : default) |
        (Constrained<DragConstraint.OnConstructionPlane>().Exists(static plane => plane.ThroughBase) ? rasm_rhino_drag_flags.through_base : default) |
        (Constrained<DragConstraint.OnConstructionPlane>().Exists(static plane => plane.ProjectsSnaps) ? rasm_rhino_drag_flags.projects_snaps : default);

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
            Option<GeometryBase> geometry = Constrained<DragConstraint.OnGeometry>().Map(static held => held.Geometry);
            rasm_rhino_point_guide guide = new() {
                geometry = (void*)geometry.Map(Interop.NativeGeometryConstPointer).IfNone(0),
                constraint = LowerConstraint(static _ => 0u),
                base_object = BaseReference,
                excluded = ExcludedObject,
                draw_bounds = DrawBounds.IfNone(default(BoundingBox)),
                @base = start.IfNone(default(Point3d)),
                distance = distance.IfNone(0d),
                flags = Flags,
                elevator = Permits.Elevator,
                has_base = start.IsSome,
                has_distance = distance.IsSome,
            };
            rasm_rhino_status status = NativeMethods.rasm_rhino_input_point_guide((void*)Interop.NativeNonConstPointer(getter), &guide);
            GC.KeepAlive(getter);
            GC.KeepAlive(geometry);
            return status;
        });
}

// --- [SNAPS]

[Flags]
public enum SmartTrackKind {
    None = 0,
    Ortho = 1,
    Tangent = 1 << 1,
    Perpendicular = 1 << 2,
    ParallelThroughTangent = 1 << 3,
    ParallelThroughPerpendicular = 1 << 4,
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

// --- [NUMBER_OPTIONS]

[SmartEnum]
public sealed partial class AngleEntry {
    public static readonly AngleEntry Degrees = new(UnitsNet.Units.AngleUnit.Degree, rasm_rhino_number_format.degrees);
    public static readonly AngleEntry Radians = new(UnitsNet.Units.AngleUnit.Radian, rasm_rhino_number_format.radians);

    internal UnitsNet.Units.AngleUnit Unit { get; }
    internal rasm_rhino_number_format Format { get; }
}

public sealed class PointOption {
    private readonly Func<GetPoint, IO<Unit>> _attach;

    private PointOption(Func<GetPoint, IO<Unit>> attach) => _attach = attach;

    internal IO<Unit> Attach(GetPoint getter) => _attach(getter);

    [SupportedOSPlatform("macos27.0")]
    public static IO<TResult> Distance<TResult>(
        RhinoDoc document, string caption, UnitsNet.Length initial, Option<UnitsNet.Length> minimum, Option<UnitsNet.Length> maximum, Func<PointOption, IO<UnitsNet.Length>, IO<TResult>> body)
        => IO.lift(() => Viewports.Units(document, Optional(document.Views.ActiveView).Map(static view => view.ActiveViewport)))
            .Bind(documentUnit => With(caption, Quantities.As(initial, documentUnit), minimum.Map(value => Quantities.As(value, documentUnit)), maximum.Map(value => Quantities.As(value, documentUnit)),
                rasm_rhino_number_format.distance, (option, read) => body(option, read.Map(value => Quantities.From(value, documentUnit)))));

    [SupportedOSPlatform("macos27.0")]
    public static IO<TResult> Angle<TResult>(
        string caption, Angle initial, AngleEntry entry, Option<Angle> minimum, Option<Angle> maximum, Func<PointOption, IO<Angle>, IO<TResult>> body) {
        double Measured(Angle value) => value.As(entry.Unit).ToDouble();
        return With(caption, Measured(initial), minimum.Map(Measured), maximum.Map(Measured), entry.Format,
            (option, read) => body(option, read.Map(value => UnitsNet.Angle.From(Quantities.Exact(value), entry.Unit))));
    }

    [SupportedOSPlatform("macos27.0")]
    private static unsafe IO<TResult> With<TResult>(
        string caption, double initial, Option<double> minimum, Option<double> maximum, rasm_rhino_number_format format, Func<PointOption, IO<double>, IO<TResult>> body)
        => from name in OptionType.Named(caption)
           from value in IO.lift(() => {
               double[] pinned = GC.AllocateArray<double>(1, pinned: true);
               pinned[0] = initial;
               return pinned;
           })
           from result in body(new PointOption(getter => Native.Call<int>(caption, (_, index) => {
               fixed (double* held = value)
               fixed (char* english = name.English, localized = name.Local) {
                   rasm_rhino_status status = NativeMethods.rasm_rhino_input_option_number((void*)Interop.NativeNonConstPointer(getter),
                       (ushort*)english, (nuint)name.English.Length, (ushort*)localized, (nuint)name.Local.Length, held,
                       Conversions.Unset(minimum), Conversions.Unset(maximum), format, index);
                   GC.KeepAlive(getter);
                   return status;
               }
           }).Map(unit)), IO.lift(() => value[0]).OnUiThread())
           select result;
}
