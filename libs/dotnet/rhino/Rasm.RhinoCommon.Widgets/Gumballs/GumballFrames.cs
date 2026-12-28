using System.ComponentModel;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.UI.Gumball;

namespace Rasm.RhinoCommon.Widgets.Gumballs;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("What turns a gumball: one of Rhino's alignments, or a plane")]
public readonly union GumballBasis(GumballAlignment, Plane);

[Description("Where a gumball stands on what it moves. What is left out stays as Rhino has it")]
public sealed record GumballPlacement {
    public Option<ViewportTarget> Viewport { get; init; }
    public Option<GumballBasis> Basis { get; init; }

    [Description("Turns with the shape of an object, as along a curve, in place of with its own frame")]
    public bool FollowsShape { get; init; }

    public Option<Point3d> Pivot { get; init; }
    public bool CentersOnBounds { get; init; }

    [Description("Which of the objects turns the gumball for all of them")]
    public Option<int> ReferenceIndex { get; init; }

    [Description("How far each scale handle stands from the middle, measured on the objects where it is left out")]
    public (Option<double> X, Option<double> Y, Option<double> Z) ScaleGrips { get; init; }

    public Option<GumballScaleMode> ScaleMode { get; init; }

    internal uint StatedGrips => ScaleGrips.X.Map(static _ => Axes.X.Mask).IfNone(0u) | ScaleGrips.Y.Map(static _ => Axes.Y.Mask).IfNone(0u) | ScaleGrips.Z.Map(static _ => Axes.Z.Mask).IfNone(0u);

    internal Vector3d Gripped(Vector3d measured) => new(ScaleGrips.X.IfNone(measured.X), ScaleGrips.Y.IfNone(measured.Y), ScaleGrips.Z.IfNone(measured.Z));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class GumballFrames {

    // --- [PLACEMENT]

    internal static IO<Seq<GumballRequest>> Placed(RhinoDoc doc, Seq<ObjectReference> subjects, GumballPlacement placement, bool individual)
        => InViewport(doc, placement.Viewport, viewport => IO.lift(() =>
            from targets in Subjects(doc, subjects)
            let objects = targets.Map(static target => target.Object)
            from space in InSpace(viewport, SpaceOf(doc, viewport, objects), objects)
            from referenced in Fault.Unless(placement.ReferenceIndex.ForAll(index => index >= 0 && index < targets.Count), RhinoReason.OutOfRange, placement.ReferenceIndex)
            let reference = placement.ReferenceIndex.Map(index => targets[index])
            let basis = placement.Basis.IfNone(() => placement.FollowsShape ? GumballAlignment.ObjectPlane : GumballSettings.AutoGumballAlignment)
            from positioned in Fault.Unless(individual || !targets.IsEmpty || basis is Plane, RhinoReason.Missing, subjects)
            let groups = individual ? targets.Map(static target => Seq(target)) : Seq(targets)
            let current = placement.Basis.IsNone && !placement.FollowsShape && reference.IsNone && (individual || targets.Count is 1)
                && viewport.ForAll(port => doc.Views.ActiveView?.ActiveViewportID == port.Id)
                && basis is GumballAlignment.WorldPlane or GumballAlignment.ConstructionPlane or GumballAlignment.ObjectPlane
            from resolved in !current && Native.Available
                ? ReadNative(doc, viewport, targets.Map(static target => target.Subject), basis, placement, individual)
                    .BindFail(error => error.Only(RhinoReason.Unavailable) ? Calls.Each(groups, (members, _) => PlaceManaged(doc, viewport, members, reference, basis, placement)) : error)
                : Calls.Each(groups, (members, _) => Place(doc, viewport, members, reference, basis, placement, current))
            select resolved.Zip(groups, (frame, members) => frame with {
                Subjects = members.Map(static target => target.Subject),
                Viewport = viewport.Map<ViewportTarget>(static port => port.Id),
            }).Strict()));

    private static Fin<GumballRequest> Place(RhinoDoc doc, Option<RhinoViewport> viewport, Seq<(ObjectReference Subject, RhinoObject Object)> group,
        Option<(ObjectReference Subject, RhinoObject Object)> reference, GumballBasis basis, GumballPlacement placement, bool current) {
        Option<GumballFrame> aligned = current ? group.Head.Filter(static item => item.Subject.Component.IsNone).Bind(static item => item.Object.AlignedGumballFrame) : None;
        return aligned.Match(Some: captured => Measure(captured.Plane, placement, placement.CentersOnBounds, group, (target, plane) => Bounds(doc, target, plane),
                placement.Pivot.IsNone && !placement.CentersOnBounds ? Some(captured) : None),
            None: () => Native.Available ? ReadNative(doc, viewport, group.Map(static target => target.Subject), basis, placement, individual: false)
                .Bind(rows => Conversions.Required(rows.Head, subject: group.Count))
                .BindFail(error => error.Only(RhinoReason.Unavailable) ? PlaceManaged(doc, viewport, group, reference, basis, placement) : error)
                : PlaceManaged(doc, viewport, group, reference, basis, placement));
    }

    private static Fin<GumballRequest> PlaceManaged(RhinoDoc doc, Option<RhinoViewport> viewport, Seq<(ObjectReference Subject, RhinoObject Object)> group,
        Option<(ObjectReference Subject, RhinoObject Object)> reference, GumballBasis basis, GumballPlacement placement) {
        Option<(ObjectReference Subject, RhinoObject Object)> anchor = reference || (group.Count is 1 ? group.Head : None);
        Fin<(Plane Plane, Option<GumballFrame> Seed)> orientation = basis switch {
            Plane plane => (plane, None),
            GumballAlignment.WorldPlane => (Plane.WorldXY, None),
            GumballAlignment.ConstructionPlane => viewport.Map(static port => port.ConstructionPlane())
                .ToFin(Fault.Of(RhinoReason.Missing, GumballAlignment.ConstructionPlane)).Map(static plane => (plane, Option<GumballFrame>.None)),
            GumballAlignment.ViewPlane => viewport.Bind(static port => Conversions.Present(port.GetCameraFrame(out Plane plane), plane))
                .ToFin(Fault.Of(RhinoReason.Declined, GumballAlignment.ViewPlane)).Map(static plane => (plane, Option<GumballFrame>.None)),
            GumballAlignment.ObjectPlane or GumballAlignment.ControlPolygon => anchor.Filter(held => placement.FollowsShape && held.Subject.Component.IsNone)
                .Bind(static held => Shaped(held.Object.Geometry)).Match(Some: static shaped => shaped.Map(static frame => (frame.Plane, Some(frame))), None: () => ObjectBasis(anchor)),
            GumballAlignment or null => Fault.Of(RhinoReason.Invalid, placement),
        };
        bool ownOrigin = group.Count is 1 && (reference.IsNone || group.Head == reference);
        bool centered = placement.CentersOnBounds
            || (basis is not Plane && (!ownOrigin || basis is GumballAlignment.WorldPlane or GumballAlignment.ConstructionPlane or GumballAlignment.ViewPlane));
        return orientation.Bind(resolved => Measure(resolved.Plane, placement, centered, group, (target, plane) => Bounds(doc, target, plane),
            ownOrigin && placement.Pivot.IsNone && !placement.CentersOnBounds ? resolved.Seed : None));
    }

    private static Fin<(Plane Plane, Option<GumballFrame> Seed)> ObjectBasis(Option<(ObjectReference Subject, RhinoObject Object)> anchor)
        => anchor.Match<Fin<(Plane, Option<GumballFrame>)>>(Some: static held => held.Subject.Component.IsSome ? Fault.Of(RhinoReason.Unavailable, held.Subject) : (held.Object.ObjectFrame(), None),
            None: static () => (Plane.WorldXY, None));

    // --- [FRAMES]

    internal static GumballFrame Raised(rhino_gumball_frame frame) => new() { Plane = frame.plane, ScaleGripDistance = frame.scale_grip_distance, ScaleMode = frame.scale_mode };

    internal static rhino_gumball_frame Lowered(GumballFrame frame, Option<Axes> extend = default)
        => new() {
            plane = frame.Plane, scale_grip_distance = frame.ScaleGripDistance, scale_mode = frame.ScaleMode,
            extend_axes = extend.Filter(static axis => axis.Single).Map(static axis => axis.Mask).IfNone(0u),
        };

    internal static rhino_object_reference Lowered(ObjectReference subject, uint document)
        => new() {
            component = new() { @object = new() { id = subject.ObjectId, document = document }, component = Conversions.Unset(subject.Component) },
            runtime_serial = subject.RuntimeSerial.IfNone(0u),
        };

    internal static Option<Axes> Extension(rhino_gumball_frame frame) => Seq(Axes.X, Axes.Y, Axes.Z).Find(axis => axis.Mask == frame.extend_axes);

    // --- [SUBJECTS]

    internal static IO<T> InViewport<T>(RhinoDoc document, Option<ViewportTarget> target, Func<Option<RhinoViewport>, IO<T>> read)
        => target.Match(Some: viewport => Viewports.With(document, viewport, held => read(Some(held.Viewport))),
            None: () => IO.lift(() => Optional(document.Views.ActiveView?.ActiveViewport)).Bind(read)).OnMainThread;

    internal static Fin<Seq<(ObjectReference Subject, RhinoObject Object)>> Subjects(RhinoDoc document, Seq<ObjectReference> subjects)
        => Calls.Each(subjects, (subject, index) =>
            from found in Conversions.Required(document.Objects.FindId(subject.ObjectId), subject: (subject, index))
            from live in Fault.Unless(!found.IsDeleted && subject.RuntimeSerial.ForAll(serial => serial == found.RuntimeSerialNumber), RhinoReason.Missing, subject)
            select (subject with { RuntimeSerial = Conversions.Present(found.RuntimeSerialNumber) }, found));

    internal static ActiveSpace SpaceOf(RhinoDoc doc, Option<RhinoViewport> viewport, Seq<RhinoObject> objects)
        => viewport.Match(Some: static port => Viewports.SpaceIn(Some(port)).Key,
            None: () => objects.Head.Map(static held => held.Attributes.Space).IfNone(() => doc.ActiveSpace));

    internal static Fin<Unit> InSpace(Option<RhinoViewport> viewport, ActiveSpace space, Seq<RhinoObject> objects)
        => Fault.Unless(objects.ForAll(held => held.Attributes is { Space: var addressSpace, ViewportId: var address } && addressSpace == space
            && (address == Guid.Empty || viewport.Exists(port => port.Id == address))), RhinoReason.Mismatched, (space, viewport.Map(static port => port.Id)));

    // --- [MEASUREMENT]

    internal static Fin<GumballFrame> Sized(GumballFrame frame, Seq<RhinoObject> objects, uint axes)
        => Measure(frame.Plane, new GumballPlacement {
            ScaleMode = frame.ScaleMode,
            ScaleGrips = (Conversions.Present((axes & Axes.X.Mask) is 0u, frame.ScaleGripDistance.X), Conversions.Present((axes & Axes.Y.Mask) is 0u, frame.ScaleGripDistance.Y),
                Conversions.Present((axes & Axes.Z.Mask) is 0u, frame.ScaleGripDistance.Z)),
        }, centered: false, objects, ObjectBounds, None).Map(static placed => placed.Frame);

    internal static Fin<GumballRequest> Measured(Seq<GeometryBase> geometry, Plane basis, GumballPlacement placement)
        => Measure(basis, placement, placement.CentersOnBounds, geometry, static (shape, plane) =>
            Conversions.Present(shape.GetBoundingBox(plane)).ToFin(Fault.Of(RhinoReason.Declined, shape.ObjectType)), None);

    private static Fin<BoundingBox> Bounds(RhinoDoc doc, (ObjectReference Subject, RhinoObject Object) target, Plane basis)
        => target.Subject.Component.Match(Some: component => {
            using ObjRef reference = new(doc, target.Subject.ObjectId, component);
            using GeometryBase? geometry = reference.Geometry();
            return geometry is not null && Rhino.Runtime.Interop.NativeGeometryConstPointer(geometry) != Rhino.Runtime.Interop.NativeGeometryConstPointer(target.Object.Geometry)
                && geometry.GetBoundingBox(basis) is { IsValid: true } box
                ? box : Fault.Of(RhinoReason.Declined, target.Subject);
        }, None: () => ObjectBounds(target.Object, basis));

    private static Fin<BoundingBox> ObjectBounds(RhinoObject item, Plane basis)
        => RhinoObject.GetTightBoundingBox([item], basis, out BoundingBox box) && box.IsValid ? box : Fault.Of(RhinoReason.Declined, item.Id);

    private static Fin<GumballRequest> Measure<T>(
        Plane basis, GumballPlacement placement, bool centered, Seq<T> geometry, Func<T, Plane, Fin<BoundingBox>> boundsOf, Option<GumballFrame> seed)
        => from valid in Fault.Unless(basis.IsValid && placement.ScaleMode.ForAll(Enum.IsDefined) && placement.Gripped(Vector3d.Zero).IsValid, RhinoReason.Invalid, (basis, placement))
           from measured in Calls.Each(geometry, (shape, _) => boundsOf(shape, basis))
           let bounds = measured.Fold(BoundingBox.Empty, BoundingBox.Union)
           let middle = bounds.IsValid ? bounds.Center : Point3d.Origin
           let at = placement.Pivot.IfNone(() => centered ? basis.PointAt(middle.X, middle.Y, middle.Z) : basis.Origin)
           from origin in Conversions.Present(at).ToFin(Fault.Of(RhinoReason.Invalid, at))
           let plane = new Plane(origin, basis.XAxis, basis.YAxis)
           let offset = origin - basis.Origin
           let local = new Vector3d(offset * basis.XAxis, offset * basis.YAxis, offset * basis.ZAxis)
           let box = Conversions.Present(bounds.IsValid, new BoundingBox(bounds.Min - local, bounds.Max - local))
           from frame in seed.Match(Some: Fin.Succ, None: () => Framed(gumball => box.Match(
               Some: measuredBox => gumball.SetFromBoundingBox(plane, measuredBox), None: () => gumball.SetFromPlane(plane)), plane))
           select Standing(frame, plane, box, placement);

    private static GumballRequest Standing(GumballFrame frame, Plane plane, Option<BoundingBox> box, GumballPlacement placement) {
        frame.Plane = plane;
        frame.ScaleGripDistance = placement.Gripped(frame.ScaleGripDistance);
        frame.ScaleMode = placement.ScaleMode.IfNone(frame.ScaleMode);
        return new(frame) { LocalBounds = box, MeasureScale = false, DerivedScaleAxes = Axes.XYZ.Mask & ~placement.StatedGrips };
    }

    private static Option<Fin<GumballFrame>> Shaped(GeometryBase geometry)
        => geometry switch {
            Curve curve => Some(Framed(gumball => gumball.SetFromCurve(curve), geometry.ObjectType)),
            Extrusion extrusion => Some(Framed(gumball => gumball.SetFromExtrusion(extrusion), geometry.ObjectType)),
            Light light => Some(Framed(gumball => gumball.SetFromLight(light), geometry.ObjectType)),
            Hatch hatch => Some(Framed(gumball => gumball.SetFromHatch(hatch), geometry.ObjectType)),
            _ => None,
        };

    private static Fin<GumballFrame> Framed(Func<GumballObject, bool> set, object subject) {
        using GumballObject gumball = new();
        return set(gumball) ? gumball.Frame : Fault.Of(RhinoReason.Declined, subject);
    }

    // --- [NATIVE]

    private static unsafe Fin<Seq<GumballRequest>> ReadNative(RhinoDoc doc, Option<RhinoViewport> viewport, Seq<ObjectReference> subjects,
        GumballBasis basis, GumballPlacement options, bool individual)
        => from alignment in Alignment(basis, options.FollowsShape)
           from rows in Native.Rows<rhino_gumball_placed_frame, rhino_gumball_placed_frame>(subjects, static value => value,
               sink => Send(doc.RuntimeSerialNumber, viewport.Map(static port => port.Id), subjects, basis, alignment, options, individual, *sink), doc)
           select rows.Map(row => new GumballRequest(Raised(row.frame)) {
               LocalBounds = Conversions.Present(row.local_bounds), Extend = Extension(row.frame), MeasureScale = false, DerivedScaleAxes = Axes.XYZ.Mask & ~options.StatedGrips,
           }).Strict();

    private static Fin<rhino_gumball_basis> Alignment(GumballBasis basis, bool shaped) => basis switch {
        GumballAlignment.ObjectPlane or GumballAlignment.ControlPolygon when shaped => rhino_gumball_basis.geometry,
        Plane or GumballAlignment.ObjectPlane or GumballAlignment.ControlPolygon => rhino_gumball_basis.@object,
        GumballAlignment.WorldPlane => rhino_gumball_basis.world,
        GumballAlignment.ConstructionPlane => rhino_gumball_basis.construction,
        GumballAlignment.ViewPlane => rhino_gumball_basis.view,
        GumballAlignment or null => Fault.Of(RhinoReason.Invalid, nameof(GumballPlacement.Basis)),
    };

    private static unsafe rhino_status Send(uint document, Option<Guid> viewport, Seq<ObjectReference> subjects,
        GumballBasis basis, rhino_gumball_basis alignment, GumballPlacement options, bool individual, rhino_rows rows) {
        Plane plane = basis is Plane given ? given : default;
        Point3d at = Conversions.Unset(options.Pivot);
        GumballScaleMode scaleMode = options.ScaleMode.IfNone(GumballScaleMode.Independent);
        nuint index = (nuint)options.ReferenceIndex.IfNone(0);
        ReadOnlySpan<rhino_object_reference> targets = subjects.Map(held => Lowered(held, document)).AsSpan();
        fixed (rhino_object_reference* pinned = targets) {
            rhino_gumball_placement placement = new() {
                subjects = pinned, subject_count = (nuint)targets.Length, reference_index = options.ReferenceIndex.IsSome ? &index : null,
                basis = alignment, plane = basis is Plane ? &plane : null, pivot = options.Pivot.IsSome ? &at : null,
                viewport = Conversions.Unset(viewport), document = document, center_on_bounds = options.CentersOnBounds,
                scale_mode = options.ScaleMode.IsSome ? &scaleMode : null, scale_distance = options.Gripped(Vector3d.Zero), scale_axes = options.StatedGrips,
                individual = individual,
            };
            return WidgetNative.rhino_gumball_frames_read(&placement, rows);
        }
    }
}
