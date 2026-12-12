using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Microsoft.Win32.SafeHandles;
using Rasm.Rhino.Document.Units;
using Rasm.Rhino.Viewport;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.DocObjects;
using Rhino.Input.Custom;
using Rhino.Runtime;
using UnitsNet;

namespace Rasm.Rhino.Commands;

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

    private static readonly Seq<(Func<DragPermits, bool> Holds, rasm_rhino_drag_flags Flag)> s_permissions = [
        (static held => held.ObjectSnap, rasm_rhino_drag_flags.object_snap),
        (static held => held.Ortho, rasm_rhino_drag_flags.ortho),
        (static held => held.TrackingLine, rasm_rhino_drag_flags.tracking_line),
        (static held => held.From, rasm_rhino_drag_flags.from),
        (static held => held.Tab, rasm_rhino_drag_flags.tab),
        (static held => held.CurveMarks, rasm_rhino_drag_flags.curve_marks),
        (static held => held.OffObject, rasm_rhino_drag_flags.off_object),
    ];

    internal rasm_rhino_drag_flags Flags =>
        s_permissions.Fold(default(rasm_rhino_drag_flags), (flags, row) => row.Holds(Permits) ? flags | row.Flag : flags) |
        (DrawBounds.IsSome ? rasm_rhino_drag_flags.draw_bounds : default) |
        (DrawsShadedMeshes ? rasm_rhino_drag_flags.shaded_meshes : default) |
        (Constraint.Case is DragConstraint.OnConstructionPlane plane
            ? (plane.ThroughBase ? rasm_rhino_drag_flags.through_base : default) | (plane.ProjectsSnaps ? rasm_rhino_drag_flags.projects_snaps : default)
            : default);

    internal rasm_rhino_point_reference BaseReference =>
        BaseObject.Map(static held => new rasm_rhino_point_reference {
            target = Target(held),
            component_kind = (int)held.GeometryComponentIndex.ComponentIndexType,
            component_index = held.GeometryComponentIndex.Index,
        }).IfNone(default(rasm_rhino_point_reference));

    internal rasm_rhino_object ExcludedObject => Excluded.Map(Target).IfNone(default(rasm_rhino_object));

    private static rasm_rhino_object Target(ObjRef reference) =>
        new() { document = Optional(reference.Document).Map(static doc => doc.RuntimeSerialNumber).IfNone(0u), id = reference.ObjectId };

    internal rasm_rhino_constraint LowerConstraint(Func<GeometryBase, uint> registerGeometry) =>
        Constraint.Map(constraint => constraint.Switch(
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
    internal unsafe IO<Unit> Configure(GetPoint getter, Option<Point3d> start, Option<double> distance) =>
        Native.Call<Unit>(this, (_, _) => {
            Option<GeometryBase> geometry = Constraint.Bind(static value => Optional(value as DragConstraint.OnGeometry)).Map(static held => held.Geometry);
            rasm_rhino_point_guide guide = new() {
                geometry = (void*)geometry.Map(Interop.NativeGeometryConstPointer).IfNone(0),
                constraint = LowerConstraint(static _ => 0u),
                base_object = BaseReference,
                excluded = ExcludedObject,
                draw_bounds = DrawBounds.IfNone(default(BoundingBox)),
                @base = start.IfNone(Point3d.Unset),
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

    internal static IO<Option<PointSnap>> Read(GetPoint getter, Point3d point) =>
        OperatingSystem.IsMacOSVersionAtLeast(27)
            ? ReadNative(getter)
            : IO.lift(() => getter.OsnapEventType is OsnapModes.None
                ? Option<PointSnap>.None
                : Some(new PointSnap(getter.OsnapEventType, OsnapModes.None) { At = Conversions.Present(point) }));

    [SupportedOSPlatform("macos27.0")]
    private static unsafe IO<Option<PointSnap>> ReadNative(GetPoint getter) =>
        IO.lift(() => Session.Native.Bind(session => session.Invoke<rasm_rhino_snap, Option<rasm_rhino_snap>>((_, found) => {
            try {
                return NativeMethods.rasm_rhino_input_snap_read((void*)Interop.NativeNonConstPointer(getter), found);
            } finally {
                GC.KeepAlive(getter);
            }
        }, (status, snap) => status is rasm_rhino_status.declined ? Option<rasm_rhino_snap>.None : status.ToFin(getter.GetType(), Some(snap)))))
        .Map(static found => found.Map(static snap => new PointSnap((OsnapModes)snap.mode, (OsnapModes)snap.secondary) {
            At = Conversions.Present(snap.point),
            Near = Conversions.Present(snap.near_point),
            Parameter = Conversions.Present(snap.parameter),
            NearParameter = Conversions.Present(snap.near_parameter),
            On = Reference(snap.on),
            Across = Reference(snap.across),
            AddedPoint = Conversions.Present(snap.added_point >= 0, snap.added_point),
            Locked = Conversions.Present(snap.tab_locked, snap.locked),
            SmartTrack = Conversions.Present(snap.inferred, (snap.smart_point, (SmartTrackKind)snap.smart_kind)),
            ConstructionPoint = snap.construction,
        }));

    private static Option<SnapReference> Reference(rasm_rhino_point_reference value) =>
        Conversions.Present(value.target.id)
            .Map(id => new SnapReference(value.target.document, id, new ComponentIndex((ComponentIndexType)value.component_kind, value.component_index)));
}

// --- [NUMBER OPTIONS]

[SupportedOSPlatform("macos27.0")]
public static class PointOptions {
    public static IO<TResult> Distance<TResult>(
        RhinoDoc document, string caption, Length initial, Option<Length> lower, Option<Length> upper, Func<Func<GetPoint, IO<Unit>>, IO<Length>, IO<TResult>> body) =>
        IO.lift(() => Viewports.Units(document, Optional(document.Views.ActiveView).Map(static view => view.ActiveViewport)))
            .Bind(documentUnit => With(caption, Quantities.As(initial, documentUnit), lower.Map(value => Quantities.As(value, documentUnit)), upper.Map(value => Quantities.As(value, documentUnit)),
                rasm_rhino_number_format.distance, (attach, read) => body(attach, read.Map(value => Quantities.From(value, documentUnit)))));

    public static IO<TResult> Angle<TResult>(
        string caption, Angle initial, bool radians, Option<Angle> lower, Option<Angle> upper,
        Func<Func<GetPoint, IO<Unit>>, IO<Angle>, IO<TResult>> body) {
        double Measured(Angle value) => (radians ? value.Radians : value.Degrees).ToDouble();
        return With(caption, Measured(initial), lower.Map(Measured), upper.Map(Measured),
            radians ? rasm_rhino_number_format.radians : rasm_rhino_number_format.degrees,
            (attach, read) => body(attach, read.Map(value => radians ? UnitsNet.Angle.FromRadians(Quantities.Exact(value)) : UnitsNet.Angle.FromDegrees(Quantities.Exact(value)))));
    }

    private static unsafe IO<TResult> With<TResult>(
        string caption, double initial, Option<double> lower, Option<double> upper, rasm_rhino_number_format format, Func<Func<GetPoint, IO<Unit>>, IO<double>, IO<TResult>> body) =>
        (from name in OptionType.Named(caption)
         from value in use(() => new NumberValue(initial))
         from result in body(getter => Native.Call<int>(caption, (_, index) => {
             fixed (char* english = name.English, localized = name.Local) {
                 rasm_rhino_status status = NativeMethods.rasm_rhino_input_option_number((void*)Interop.NativeNonConstPointer(getter),
                     (ushort*)english, (nuint)name.English.Length, (ushort*)localized, (nuint)name.Local.Length, value.Pointer,
                     Conversions.Unset(lower), Conversions.Unset(upper), format, index);
                 GC.KeepAlive(getter);
                 GC.KeepAlive(value);
                 return status;
             }
         }).Map(unit), IO.lift(() => *value.Pointer).OnUiThread())
         select result).Bracket();

    private sealed unsafe class NumberValue : SafeHandleZeroOrMinusOneIsInvalid {
        internal NumberValue(double initial) : base(ownsHandle: true) {
            SetHandle((nint)NativeMemory.Alloc(sizeof(double)));
            *Pointer = initial;
        }

        internal double* Pointer {
            get {
                ObjectDisposedException.ThrowIf(IsClosed, this);
                return (double*)handle;
            }
        }

        protected override bool ReleaseHandle() {
            NativeMemory.Free((void*)handle);
            return true;
        }
    }
}
