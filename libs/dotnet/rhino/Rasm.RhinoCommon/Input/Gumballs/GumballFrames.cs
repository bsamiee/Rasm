using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.UI.Gumball;

namespace Rasm.RhinoCommon.Input.Gumballs;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union GumballShape(Line, Plane, Arc, Circle, Ellipse, Curve, Extrusion, Light, Hatch, BoundingBox, Box);

public closed record GumballSource {
    public sealed record Shape(GumballShape Of) : GumballSource;

    public sealed record Geometry(GeometryBase Of) : GumballSource {
        public Plane Plane { get; init; } = Plane.WorldXY;
    }

    public sealed record Objects(RhinoDoc Document, Seq<Guid> Ids) : GumballSource {
        public Option<Plane> Plane { get; init; }
    }
}

public sealed record GumballSubject(Guid ObjectId, Option<ComponentIndex> Component = default) {
    public Option<uint> RuntimeSerial { get; init; }

    public static GumballSubject Of(ObjRef reference)
        => new(reference.ObjectId, Conversions.Present(reference.GeometryComponentIndex)) { RuntimeSerial = Conversions.Present(reference.RuntimeSerialNumber) };

    internal rhino_gumball_subject Lowered(uint document)
        => new() {
            target = new() { @object = new() { id = ObjectId, document = document }, component = Conversions.Unset(Component) },
            runtime_serial = RuntimeSerial.IfNone(0u),
        };
}

public closed record GumballBasis {
    public sealed record Aligned(GumballAlignment Alignment) : GumballBasis;

    public sealed record Geometry : GumballBasis;

    public sealed record Fixed(Plane Plane) : GumballBasis;
}

public closed record GumballPivot {
    public sealed record BoundsCenter : GumballPivot;

    public sealed record Fixed(Point3d Point) : GumballPivot;
}

public sealed record GumballPlacement {
    public Option<ViewportTarget> Viewport { get; init; }
    public Option<GumballBasis> Basis { get; init; }
    public Option<GumballPivot> Pivot { get; init; }
    public Option<int> ReferenceIndex { get; init; }
    public GumballScale Scale { get; init; } = new();
}

public sealed record GumballScale(Option<double> X = default, Option<double> Y = default, Option<double> Z = default, Option<GumballScaleMode> Mode = default) {
    internal uint Specified => X.Map(static _ => Axes.X.Mask).IfNone(0u) | Y.Map(static _ => Axes.Y.Mask).IfNone(0u) | Z.Map(static _ => Axes.Z.Mask).IfNone(0u);

    internal Vector3d Sized(Vector3d measured) => new(X.IfNone(measured.X), Y.IfNone(measured.Y), Z.IfNone(measured.Z));
}

public sealed record GumballPlacedFrame(GumballFrame Frame, Option<BoundingBox> LocalBounds) {
    public Seq<GumballSubject> Subjects { get; init; }
    public Option<Guid> Viewport { get; init; }
    public Option<Axes> Extend { get; init; }
    internal uint DerivedScaleAxes { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GumballFrames {

    // --- [PLACEMENT]

    public static IO<Option<Plane>> Live(RhinoDoc document)
        => IO.lift(() => Conversions.Present(document.GetGumballPlane(out Plane plane), plane)).OnMainThread;

    public static IO<GumballFrame> Of(GumballSource source)
        => (source switch {
            GumballSource.Shape { Of: var shape } => IO.lift(() => FromShape(shape)),
            GumballSource.Geometry geometry => Of(Seq(geometry.Of), geometry.Plane, new GumballPivot.BoundsCenter()).Map(static placed => placed.Frame),
            GumballSource.Objects objects => Resolve(objects.Document, objects.Ids.Map(static id => new GumballSubject(id)),
                new GumballPlacement { Basis = objects.Plane.Map<GumballBasis>(static plane => new GumballBasis.Fixed(plane)) }).Map(static placed => placed.Frame),
        }).OnMainThread;

    public static IO<GumballPlacedFrame> Of(Seq<GeometryBase> geometry, Plane basis, Option<GumballPivot> pivot = default, Option<GumballScale> scale = default)
        => IO.lift(() => Measure(basis, pivot, scale.IfNone(static () => new GumballScale()), geometry, static (shape, plane) =>
            Conversions.Present(shape.GetBoundingBox(plane)).ToFin(Fault.Of(RhinoReason.Declined, shape.ObjectType)), None)).OnMainThread;

    public static IO<GumballPlacedFrame> Resolve(RhinoDoc document, Seq<GumballSubject> subjects, Option<GumballPlacement> placement = default)
        => Layout(document, subjects, placement.IfNone(static () => new GumballPlacement()), individual: false).Bind(rows => IO.lift(Conversions.Required(rows.Head, subject: subjects)));

    public static IO<Seq<GumballPlacedFrame>> Each(RhinoDoc document, Seq<GumballSubject> subjects, Option<GumballPlacement> placement = default)
        => Layout(document, subjects, placement.IfNone(static () => new GumballPlacement()), individual: true);

    private static IO<Seq<GumballPlacedFrame>> Layout(RhinoDoc doc, Seq<GumballSubject> subjects, GumballPlacement placement, bool individual)
        => InViewport(doc, placement.Viewport, viewport => IO.lift(() =>
            from targets in Subjects(doc, subjects)
            let objects = targets.Map(static target => target.Object)
            from space in InSpace(viewport, SpaceOf(doc, viewport, objects), objects)
            from referenced in Fault.Unless(placement.ReferenceIndex.ForAll(index => index >= 0 && index < targets.Count), RhinoReason.OutOfRange, placement.ReferenceIndex)
            let reference = placement.ReferenceIndex.Map(index => targets[index])
            let basis = placement.Basis.IfNone(static () => new GumballBasis.Aligned(GumballSettings.AutoGumballAlignment))
            from positioned in Fault.Unless(individual || !targets.IsEmpty || basis is GumballBasis.Fixed, RhinoReason.Missing, subjects)
            let groups = individual ? targets.Map(static target => Seq(target)) : Seq(targets)
            let current = placement.Basis.IsNone && reference.IsNone && (individual || targets.Count is 1)
                && viewport.ForAll(port => doc.Views.ActiveView?.ActiveViewportID == port.Id)
                && basis is GumballBasis.Aligned { Alignment: GumballAlignment.WorldPlane or GumballAlignment.ConstructionPlane or GumballAlignment.ObjectPlane }
            from resolved in !current && Native.Available
                ? ReadNative(doc, viewport, targets.Map(static target => target.Subject), basis, placement, individual)
                    .BindFail(error => error.Only(RhinoReason.Unavailable) ? Calls.Each(groups, (members, _) => PlaceManaged(doc, viewport, members, reference, basis, placement)) : error)
                : Calls.Each(groups, (members, _) => Place(doc, viewport, members, reference, basis, placement, current))
            select resolved.Zip(groups, (frame, members) => frame with {
                Subjects = members.Map(static target => target.Subject),
                Viewport = viewport.Map(static port => port.Id),
            }).Strict()));

    private static Fin<GumballPlacedFrame> Place(RhinoDoc doc, Option<RhinoViewport> viewport, Seq<(GumballSubject Subject, RhinoObject Object)> group,
        Option<(GumballSubject Subject, RhinoObject Object)> reference, GumballBasis basis, GumballPlacement placement, bool current) {
        Option<GumballFrame> aligned = current ? group.Head.Filter(static item => item.Subject.Component.IsNone).Bind(static item => item.Object.AlignedGumballFrame) : None;
        return aligned.Match(Some: captured => Measure(captured.Plane, placement.Pivot, placement.Scale, group, (target, plane) => Bounds(doc, target, plane), placement.Pivot.IsNone ? Some(captured) : None),
            None: () => Native.Available ? ReadNative(doc, viewport, group.Map(static target => target.Subject), basis, placement, individual: false)
                .Bind(rows => Conversions.Required(rows.Head, subject: group.Count))
                .BindFail(error => error.Only(RhinoReason.Unavailable) ? PlaceManaged(doc, viewport, group, reference, basis, placement) : error)
                : PlaceManaged(doc, viewport, group, reference, basis, placement));
    }

    private static Fin<GumballPlacedFrame> PlaceManaged(RhinoDoc doc, Option<RhinoViewport> viewport, Seq<(GumballSubject Subject, RhinoObject Object)> group,
        Option<(GumballSubject Subject, RhinoObject Object)> reference, GumballBasis basis, GumballPlacement placement) {
        Option<(GumballSubject Subject, RhinoObject Object)> anchor = reference || (group.Count is 1 ? group.Head : None);
        Fin<(Plane Plane, Option<GumballFrame> Seed)> orientation = basis switch {
            GumballBasis.Fixed fixedBasis => (fixedBasis.Plane, None),
            GumballBasis.Aligned { Alignment: GumballAlignment.WorldPlane } => (Plane.WorldXY, None),
            GumballBasis.Aligned { Alignment: GumballAlignment.ConstructionPlane } => viewport.Map(static port => port.ConstructionPlane())
                .ToFin(Fault.Of(RhinoReason.Missing, basis)).Map(static plane => (plane, Option<GumballFrame>.None)),
            GumballBasis.Aligned { Alignment: GumballAlignment.ViewPlane } => viewport.Bind(static port => Conversions.Present(port.GetCameraFrame(out Plane plane), plane))
                .ToFin(Fault.Of(RhinoReason.Declined, basis)).Map(static plane => (plane, Option<GumballFrame>.None)),
            GumballBasis.Aligned { Alignment: GumballAlignment.ObjectPlane or GumballAlignment.ControlPolygon } => ObjectBasis(anchor),
            GumballBasis.Geometry => anchor.Bind(static held => held.Subject.Component.IsNone ? ShapeOf(held.Object.Geometry) : None)
                .Match(Some: shape => FromShape(shape).Map(static frame => (frame.Plane, Some(frame))), None: () => ObjectBasis(anchor)),
            GumballBasis.Aligned => Fault.Of(RhinoReason.Invalid, basis),
        };
        bool ownOrigin = group.Count is 1 && (reference.IsNone || group.Head == reference);
        bool centered = basis is not GumballBasis.Fixed && (!ownOrigin || basis is GumballBasis.Aligned {
            Alignment: GumballAlignment.WorldPlane or GumballAlignment.ConstructionPlane or GumballAlignment.ViewPlane,
        });
        Option<GumballPivot> pivot = placement.Pivot || Conversions.Present<GumballPivot>(centered, new GumballPivot.BoundsCenter());
        return orientation.Bind(resolved => Measure(resolved.Plane, pivot, placement.Scale, group, (target, plane) => Bounds(doc, target, plane),
            ownOrigin && placement.Pivot.IsNone ? resolved.Seed : None));
    }

    private static Fin<(Plane Plane, Option<GumballFrame> Seed)> ObjectBasis(Option<(GumballSubject Subject, RhinoObject Object)> anchor)
        => anchor.Match<Fin<(Plane, Option<GumballFrame>)>>(Some: static held => held.Subject.Component.IsSome ? Fault.Of(RhinoReason.Unavailable, held.Subject) : (held.Object.ObjectFrame(), None),
            None: static () => (Plane.WorldXY, None));

    // --- [FRAMES]

    public static unsafe IO<Transform> Between(GumballFrame from, GumballFrame to, GumballScaleMode mode)
        => IO.lift(() => Native.Available ? Native.Value<Transform>(mode, transform => {
            rhino_gumball_frame first = Lowered(from);
            rhino_gumball_frame last = Lowered(to);
            return HostNative.rhino_gumball_frame_xform(&first, &last, mode, transform);
        }) : Fault.Of(RhinoReason.Unavailable, mode)).OnMainThread;

    internal static GumballFrame Raised(rhino_gumball_frame frame) => new() { Plane = frame.plane, ScaleGripDistance = frame.scale_grip_distance, ScaleMode = frame.scale_mode };

    internal static rhino_gumball_frame Lowered(GumballFrame frame, Option<Axes> extend = default)
        => new() {
            plane = frame.Plane, scale_grip_distance = frame.ScaleGripDistance, scale_mode = frame.ScaleMode,
            reserved = extend.Filter(static axis => axis.Single).Map(static axis => 1u + (uint)System.Numerics.BitOperations.TrailingZeroCount(axis.Mask)).IfNone(0u),
        };

    internal static Option<Axes> Extension(rhino_gumball_frame frame) => Optional(Seq(Axes.X, Axes.Y, Axes.Z).AsEnumerable().ElementAtOrDefault((int)frame.reserved - 1));

    // --- [SUBJECTS]

    internal static IO<T> InViewport<T>(RhinoDoc document, Option<ViewportTarget> target, Func<Option<RhinoViewport>, IO<T>> read)
        => target.Match(Some: viewport => Viewports.With(document, viewport, held => read(Some(held.Viewport))),
            None: () => IO.lift(() => Optional(document.Views.ActiveView?.ActiveViewport)).Bind(read)).OnMainThread;

    internal static Fin<Seq<(GumballSubject Subject, RhinoObject Object)>> Subjects(RhinoDoc document, Seq<GumballSubject> subjects)
        => Calls.Each(subjects, (subject, index) =>
            from found in Conversions.Required(document.Objects.FindId(subject.ObjectId), subject: (subject, index))
            from live in Fault.Unless(!found.IsDeleted && subject.RuntimeSerial.ForAll(serial => serial == found.RuntimeSerialNumber), RhinoReason.Missing, subject)
            select (subject with { RuntimeSerial = Conversions.Present(found.RuntimeSerialNumber) }, found));

    internal static ActiveSpace SpaceOf(RhinoDoc doc, Option<RhinoViewport> viewport, Seq<RhinoObject> objects)
        => viewport.Match(Some: static port => Viewports.SpaceIn(Some(port)) == Space.Page ? ActiveSpace.PageSpace : ActiveSpace.ModelSpace,
            None: () => objects.Head.Map(static held => held.Attributes.Space).IfNone(() => doc.ActiveSpace));

    internal static Fin<Unit> InSpace(Option<RhinoViewport> viewport, ActiveSpace space, Seq<RhinoObject> objects)
        => Fault.Unless(objects.ForAll(held => held.Attributes is { Space: var addressSpace, ViewportId: var address } && addressSpace == space
            && (address == Guid.Empty || viewport.Exists(port => port.Id == address))), RhinoReason.Mismatched, (space, viewport.Map(static port => port.Id)));

    // --- [MEASUREMENT]

    internal static Fin<GumballFrame> Sized(GumballFrame frame, Seq<RhinoObject> objects, uint axes)
        => Measure(frame.Plane, None, new GumballScale {
            Mode = Some(frame.ScaleMode),
            X = Conversions.Present((axes & Axes.X.Mask) is 0u, frame.ScaleGripDistance.X),
            Y = Conversions.Present((axes & Axes.Y.Mask) is 0u, frame.ScaleGripDistance.Y),
            Z = Conversions.Present((axes & Axes.Z.Mask) is 0u, frame.ScaleGripDistance.Z),
        }, objects, ObjectBounds, None).Map(static placed => placed.Frame);

    private static Fin<BoundingBox> Bounds(RhinoDoc doc, (GumballSubject Subject, RhinoObject Object) target, Plane basis)
        => target.Subject.Component.Match(Some: component => {
            using ObjRef reference = new(doc, target.Subject.ObjectId, component);
            using GeometryBase? geometry = reference.Geometry();
            return geometry is not null && Rhino.Runtime.Interop.NativeGeometryConstPointer(geometry) != Rhino.Runtime.Interop.NativeGeometryConstPointer(target.Object.Geometry)
                && geometry.GetBoundingBox(basis) is { IsValid: true } box
                ? box : Fault.Of(RhinoReason.Declined, target.Subject);
        }, None: () => ObjectBounds(target.Object, basis));

    private static Fin<BoundingBox> ObjectBounds(RhinoObject item, Plane basis)
        => RhinoObject.GetTightBoundingBox([item], basis, out BoundingBox box) && box.IsValid ? box : Fault.Of(RhinoReason.Declined, item.Id);

    private static Fin<GumballPlacedFrame> Measure<T>(Plane basis, Option<GumballPivot> pivot, GumballScale scale, Seq<T> geometry, Func<T, Plane, Fin<BoundingBox>> boundsOf, Option<GumballFrame> seed)
        => from valid in Fault.Unless(basis.IsValid && scale.Mode.ForAll(Enum.IsDefined) && scale.Sized(Vector3d.Zero).IsValid, RhinoReason.Invalid, (basis, scale))
           from measured in Calls.Each(geometry, (shape, _) => boundsOf(shape, basis))
           let bounds = measured.Fold(BoundingBox.Empty, BoundingBox.Union)
           let middle = bounds.IsValid ? bounds.Center : Point3d.Origin
           let at = pivot.Match(Some: held => held switch {
               GumballPivot.Fixed fixedPivot => fixedPivot.Point,
               GumballPivot.BoundsCenter => basis.PointAt(middle.X, middle.Y, middle.Z),
           }, None: () => basis.Origin)
           from origin in Conversions.Present(at).ToFin(Fault.Of(RhinoReason.Invalid, at))
           let plane = new Plane(origin, basis.XAxis, basis.YAxis)
           let offset = origin - basis.Origin
           let local = new Vector3d(offset * basis.XAxis, offset * basis.YAxis, offset * basis.ZAxis)
           let box = Conversions.Present(bounds.IsValid, new BoundingBox(bounds.Min - local, bounds.Max - local))
           from initialized in seed.Match(Some: Fin.Succ, None: () => box.Match(
               Some: measuredBox => FromShape(new Box(plane, measuredBox)), None: () => FromShape(plane)))
           select Placed(initialized, plane, box, scale);

    private static GumballPlacedFrame Placed(GumballFrame frame, Plane plane, Option<BoundingBox> box, GumballScale scale) {
        frame.Plane = plane;
        frame.ScaleGripDistance = scale.Sized(frame.ScaleGripDistance);
        frame.ScaleMode = scale.Mode.IfNone(frame.ScaleMode);
        return new(frame, box) { DerivedScaleAxes = Axes.XYZ.Mask & ~scale.Specified };
    }

    private static Option<GumballShape> ShapeOf(GeometryBase geometry)
        => geometry switch {
            Curve curve => Some<GumballShape>(curve),
            Extrusion extrusion => Some<GumballShape>(extrusion),
            Light light => Some<GumballShape>(light),
            Hatch hatch => Some<GumballShape>(hatch),
            _ => None,
        };

    private static Fin<GumballFrame> FromShape(GumballShape shape) {
        using GumballObject gumball = new();
        return (shape switch {
            Line line => gumball.SetFromLine(line),
            Plane plane => gumball.SetFromPlane(plane),
            Arc arc => gumball.SetFromArc(arc),
            Circle circle => gumball.SetFromCircle(circle),
            Ellipse ellipse => gumball.SetFromEllipse(ellipse),
            Curve curve => gumball.SetFromCurve(curve),
            Extrusion extrusion => gumball.SetFromExtrusion(extrusion),
            Light light => gumball.SetFromLight(light),
            Hatch hatch => gumball.SetFromHatch(hatch),
            BoundingBox box => gumball.SetFromBoundingBox(box),
            Box box => gumball.SetFromBoundingBox(box.Plane, new BoundingBox(box.X.Min, box.Y.Min, box.Z.Min, box.X.Max, box.Y.Max, box.Z.Max)),
            null => false,
        }) ? gumball.Frame : Fault.Of(RhinoReason.Declined, shape);
    }

    // --- [NATIVE]

    private static unsafe Fin<Seq<GumballPlacedFrame>> ReadNative(RhinoDoc doc, Option<RhinoViewport> viewport, Seq<GumballSubject> subjects,
        GumballBasis basis, GumballPlacement options, bool individual)
        => from alignment in Alignment(basis)
           from rows in Native.Rows<rhino_gumball_placed_frame, rhino_gumball_placed_frame>(subjects, static value => value,
               sink => Send(doc.RuntimeSerialNumber, viewport.Map(static port => port.Id), subjects, basis, alignment, options, individual, *sink), doc)
           select rows.Map(row => new GumballPlacedFrame(Raised(row.frame), Conversions.Present(row.local_bounds)) {
               Extend = Extension(row.frame), DerivedScaleAxes = Axes.XYZ.Mask & ~options.Scale.Specified,
           }).Strict();

    private static Fin<rhino_gumball_basis> Alignment(GumballBasis basis) => basis switch {
        GumballBasis.Geometry => rhino_gumball_basis.geometry,
        GumballBasis.Fixed or GumballBasis.Aligned { Alignment: GumballAlignment.ObjectPlane or GumballAlignment.ControlPolygon } => rhino_gumball_basis.@object,
        GumballBasis.Aligned { Alignment: GumballAlignment.WorldPlane } => rhino_gumball_basis.world,
        GumballBasis.Aligned { Alignment: GumballAlignment.ConstructionPlane } => rhino_gumball_basis.construction,
        GumballBasis.Aligned { Alignment: GumballAlignment.ViewPlane } => rhino_gumball_basis.view,
        GumballBasis.Aligned => Fault.Of(RhinoReason.Invalid, basis),
    };

    private static unsafe rhino_status Send(uint document, Option<Guid> viewport, Seq<GumballSubject> subjects,
        GumballBasis basis, rhino_gumball_basis alignment, GumballPlacement options, bool individual, rhino_rows rows) {
        Plane plane = basis is GumballBasis.Fixed fixedBasis ? fixedBasis.Plane : default;
        Option<Point3d> pivot = options.Pivot.Bind(static held => held is GumballPivot.Fixed fixedPivot ? Some(fixedPivot.Point) : None);
        Point3d at = Conversions.Unset(pivot);
        GumballScaleMode scaleMode = options.Scale.Mode.IfNone(GumballScaleMode.Independent);
        nuint index = (nuint)options.ReferenceIndex.IfNone(0);
        ReadOnlySpan<rhino_gumball_subject> targets = subjects.Map(held => held.Lowered(document)).AsSpan();
        fixed (rhino_gumball_subject* pinned = targets) {
            rhino_gumball_placement placement = new() {
                subjects = pinned, subject_count = (nuint)targets.Length, reference_index = options.ReferenceIndex.IsSome ? &index : null,
                basis = alignment, plane = basis is GumballBasis.Fixed ? &plane : null, pivot = pivot.IsSome ? &at : null,
                viewport = Conversions.Unset(viewport), document = document, center_on_bounds = options.Pivot.Exists(static held => held is GumballPivot.BoundsCenter),
                scale_mode = options.Scale.Mode.IsSome ? &scaleMode : null, scale_distance = options.Scale.Sized(Vector3d.Zero), scale_axes = options.Scale.Specified,
                individual = individual,
            };
            return HostNative.rhino_gumball_placement_read(&placement, rows);
        }
    }
}
