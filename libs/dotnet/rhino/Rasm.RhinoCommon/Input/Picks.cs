using System.ComponentModel;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Viewport;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Input.Custom;

namespace Rasm.RhinoCommon.Input;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A place on a face of the model, with the plane that touches the face there, its normal outward")]
public sealed record FaceHit(RhinoObject Object, ComponentIndex Face, Plane Frame) {
    internal const ObjectType Faced = ObjectType.Brep | ObjectType.Extrusion | ObjectType.Surface | ObjectType.Mesh | ObjectType.SubD;

    public Option<Plane> Plane { get; init; }
    public PlacedObject Piece { get => field ?? new(Object, Transform.Identity, []); init; }

    public Point3d At => Frame.Origin;
    public (Seq<Guid> Path, ComponentIndex Face) Target => (Piece.Path, Face);
    public Option<Layer> Layer => Optional(Object.Document).Bind(doc => Optional(doc.Layers.FindIndex(Piece.Object.Attributes.LayerIndex)));

    internal Option<FaceHit> Landed(Point3d point, double tolerance)
        => Conversions.Present(point).Filter(held => At.DistanceTo(held) <= tolerance)
            .Map(held => this with { Frame = Frame with { Origin = held }, Plane = Plane.Map(plane => plane with { Origin = held }) });

    [Description("Place of the same piece nearest a point, on whichever of its faces that is")]
    internal Option<FaceHit> Nearest(Point3d near, double tolerance) => Of(Piece, near, tolerance);

    internal static Option<FaceHit> Of(ObjRef reference, Point3d near, double tolerance)
        => Optional(reference.Object()).Bind(found => found is InstanceObject block
            ? toSeq(Instances.Placed(block, reference.GeometryComponentIndex).Filter(static piece => piece.Shows()).Choose(piece => Of(piece, near, tolerance))
                .OrderBy(hit => hit.At.DistanceToSquared(near))).Head
            : from face in Optional<GeometryBase>(reference.Face()) || Optional<GeometryBase>(reference.Trim()?.Face) || Optional<GeometryBase>(reference.Surface())
                  || Optional<GeometryBase>(reference.SubD()) || Optional(reference.Geometry())
              from hit in Sampled(face, near, tolerance, reference.GeometryComponentIndex)
              select new FaceHit(found, hit.Component, hit.Frame) { Plane = hit.Plane });

    private static Option<FaceHit> Of(PlacedObject piece, Point3d near, double tolerance) {
        return (piece.Object.ObjectType & Faced) is ObjectType.None || !piece.Placement.TryGetInverse(out Transform local) ? None
            : Optional(piece.Object.Geometry).Bind(shape => Sampled(shape, local * near, tolerance, ComponentIndex.Unset))
                .Map(hit => new FaceHit(piece.Owner, hit.Component, Placed(hit.Frame)) { Plane = hit.Plane.Map(Placed), Piece = piece });

        Plane Placed(Plane frame) {
            (Point3d origin, Vector3d x, Vector3d y) = (piece.Placement * frame.Origin, piece.Placement * frame.XAxis, piece.Placement * frame.YAxis);
            return piece.Placement.Determinant < 0d ? new Plane(origin, y, x) : new Plane(origin, x, y);
        }
    }

    internal static Option<Plane> Framed(GeometryBase geometry, Point3d at)
        => Sampled(geometry, at, None, ComponentIndex.Unset).Map(static hit => hit.Frame);

    private static Option<(Plane Frame, Option<Plane> Plane, ComponentIndex Component)> Sampled(
        GeometryBase geometry, Point3d at, Option<double> tolerance, ComponentIndex component)
        => geometry switch {
            Curve curve when curve.ClosestPoint(at, out double t) && curve.FrameAt(t, out Plane frame)
                => Sample(frame, None, component),
            Surface surface when surface.ClosestPoint(at, out double u, out double v) && surface.FrameAt(u, v, out Plane frame)
                => Sample(Oriented(surface, frame), tolerance.Bind(distance => surface.TryGetPlane(out Plane flat, distance)
                        ? Some(Oriented(surface, flat) with { Origin = frame.Origin }) : None),
                    surface is BrepFace face ? ComponentOf(component, face.ComponentIndex()) : component),
            Brep brep when brep.ClosestPoint(at, out Point3d point, out ComponentIndex nearest, out double _, out double _, 0d, out Vector3d _)
                    && nearest.ComponentIndexType is ComponentIndexType.BrepFace
                => Sampled(brep.Faces[nearest.Index], point, tolerance, ComponentOf(component, nearest)),
            Extrusion extrusion => Extruded(extrusion, at, tolerance, component),
            SubD subd when subd.ClosestPoint(at, out Point3d _, out SubDComponentParameter parameter)
                    && subd.Evaluate(parameter, out Point3d point, out Vector3d normal)
                => Sample(new Plane(point, normal), None, ComponentOf(component, parameter.ActiveFaceId is 0u
                    ? parameter.ComponentIndex : new ComponentIndex(ComponentIndexType.SubdFace, (int)parameter.ActiveFaceId))),
            Mesh mesh => Optional(mesh.ClosestMeshPoint(at, 0d)).Bind(hit => Meshed(mesh, hit, tolerance, component)),
            _ => None,
        };

    private static Option<(Plane Frame, Option<Plane> Plane, ComponentIndex Component)> Extruded(
        Extrusion extrusion, Point3d at, Option<double> tolerance, ComponentIndex component) {
        using Surface? wall = component.ComponentIndexType is ComponentIndexType.ExtrusionWallSurface ? extrusion.WallSurface(component) : null;
        return Optional(wall).Bind(held => Sampled(held, at, tolerance, component))
            .IfNone(() => ExtrudedFace(extrusion, at, tolerance, component));
    }

    private static Option<(Plane Frame, Option<Plane> Plane, ComponentIndex Component)> ExtrudedFace(
        Extrusion extrusion, Point3d at, Option<double> tolerance, ComponentIndex component) {
        using Brep? brep = extrusion.ToBrep(splitKinkyFaces: false);
        ComponentIndex face = extrusion.GetBrepFormComponentIndex(component);
        return Optional(brep).Bind(held => Sampled(face.ComponentIndexType is ComponentIndexType.BrepFace && face.Index >= 0 && face.Index < held.Faces.Count
                ? held.Faces[face.Index] : held, at, tolerance, component))
            .Map(hit => (hit.Frame, hit.Plane, component));
    }

    private static Option<(Plane Frame, Option<Plane> Plane, ComponentIndex Component)> Meshed(
        Mesh mesh, MeshPoint hit, Option<double> tolerance, ComponentIndex component) {
        MeshFace corners = mesh.Faces[hit.FaceIndex];
        Plane flat = new(mesh.Vertices.Point3dAt(corners.A), mesh.Vertices.Point3dAt(corners.B), mesh.Vertices.Point3dAt(corners.C));
        Vector3d normal = mesh.NormalAt(hit);
        return Sample(new Plane(hit.Point, normal.IsValid && !normal.IsZero ? normal : flat.Normal),
            tolerance.Filter(distance => flat.IsValid && (corners.IsTriangle || double.Abs(flat.DistanceTo(mesh.Vertices.Point3dAt(corners.D))) <= distance))
                .Map(_ => flat with { Origin = hit.Point }),
            ComponentOf(component, new ComponentIndex(ComponentIndexType.MeshFace, hit.FaceIndex)));
    }

    private static Option<(Plane Frame, Option<Plane> Plane, ComponentIndex Component)> Sample(Plane frame, Option<Plane> plane, ComponentIndex component)
        => Conversions.Present(frame.IsValid, (frame, plane, component));

    private static ComponentIndex ComponentOf(ComponentIndex picked, ComponentIndex nearest)
        => picked.ComponentIndexType is ComponentIndexType.InvalidType or ComponentIndexType.BrepEdge ? nearest : picked;

    private static Plane Oriented(Surface surface, Plane plane)
        => surface is BrepFace { OrientationIsReversed: true } ? new Plane(plane.Origin, plane.YAxis, plane.XAxis) : plane;
}

[Description("Asks what lies under a point of a viewport, or inside a rectangle of it, in its pixels. Crossing also takes what the rectangle cuts")]
public sealed record PickRequest {
    public PickRequest(System.Drawing.Point client) => (Style, Client) = (PickStyle.PointPick, new System.Drawing.Rectangle(client, System.Drawing.Size.Empty));

    public PickRequest(System.Drawing.Rectangle client, bool crossing = false) => (Style, Client) = (crossing ? PickStyle.CrossingPick : PickStyle.WindowPick, client);

    public PickStyle Style { get; }
    public System.Drawing.Rectangle Client { get; }
    public ViewportTarget Viewport { get; init; } = ViewportTarget.Active;
    public Option<PickMode> PickMode { get; init; }
    public GeometryAttributeFilter Attributes { get; init; }
    public Option<bool> PickGroupsEnabled { get; init; }
    public Option<bool> SubObjectSelectionEnabled { get; init; }
    public Option<Func<ObjRef, int>> Selection { get; init; }
}

public readonly ref struct PickCandidate {
    private readonly ref readonly rhino_pick_filter_event _candidate;

    internal PickCandidate(ref readonly rhino_pick_filter_event candidate) => _candidate = ref candidate;

    public Option<RhinoObject> Object => Optional(RhinoObject.FromRuntimeSerialNumber(_candidate.@object));

    public ObjectType ObjectType => _candidate.object_type;

    public Option<RhinoView> View => Optional(RhinoView.FromRuntimeSerialNumber(_candidate.view));

    public PickStyle PickStyle => _candidate.style;

    public PickMode PickMode => _candidate.mode;

    public bool PickGroupsEnabled => _candidate.flags.HasFlag(rhino_pick_flags.pick_groups);

    public bool SubObjectSelectionEnabled => _candidate.flags.HasFlag(rhino_pick_flags.sub_object_selection);

    public bool IgnoresSelection => _candidate.flags.HasFlag(rhino_pick_flags.ignore_selection);

    public bool IgnoresLayerLocking => _candidate.flags.HasFlag(rhino_pick_flags.ignore_layer_locking);

    public bool IgnoresLayerVisibility => _candidate.flags.HasFlag(rhino_pick_flags.ignore_layer_visibility);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Picks {
    // --- [CONTEXTS]

    public static IO<T> Within<T>(RhinoDoc doc, PickRequest request, Func<PickContext, IO<T>> body)
        => Viewports.With(doc, request.Viewport, row =>
            InViewport(row.View, row.Viewport, row.Pending, Framed(row.View, row.Viewport, request, body))).OnMainThread;

    public static IO<T> Within<T>(RhinoViewport viewport, PickRequest request, Func<PickContext, IO<T>> body)
        => (from view in IO.lift(() => Conversions.Required(viewport.ParentView))
            from detail in IO.lift(() => Detail(view, viewport))
            from value in InViewport(view, viewport, detail, Framed(view, viewport, request, body))
            select value).OnMainThread;

    private static Fin<Option<DetailViewObject>> Detail(RhinoView view, RhinoViewport viewport)
        => view is RhinoPageView page && page.ActiveViewportID != viewport.Id && viewport.ViewportType is ViewportType.DetailViewport
            ? Conversions.Rows(page.GetDetailViews()).Find(detail => {
                using RhinoViewport port = detail.Viewport;
                return port.Id == viewport.Id;
            }).ToFin(Fault.Of(RhinoReason.Missing, viewport.Id)).Map(Some)
            : Option<DetailViewObject>.None;

    private static IO<T> Framed<T>(RhinoView view, RhinoViewport viewport, PickRequest request, Func<PickContext, IO<T>> body)
        => (from frame in IO.lift(() => Frame(viewport, request))
            from mode in request.PickMode.Match(
                Some: IO.pure,
                None: () => Scopes.Acquired(IO.lift(() => Optional(viewport.DisplayMode)))
                    .Map(static display => display.Exists(static held => held.SupportsShading) ? PickMode.Shaded : PickMode.Wireframe)
                    .Bracket())
            from context in use(static () => new PickContext())
            from configured in IO.lift(() => {
                context.View = view;
                context.PickStyle = request.Style;
                context.PickLine = frame.Ray;
                context.PickMode = mode;
                request.PickGroupsEnabled.Iter(enabled => context.PickGroupsEnabled = enabled);
                request.SubObjectSelectionEnabled.Iter(enabled => context.SubObjectSelectionEnabled = enabled);
                context.SetPickTransform(frame.Transform);
                context.UpdateClippingPlanes();
            })
            from value in body(context)
            select value).Bracket();

    private static Fin<(Transform Transform, Line Ray)> Frame(RhinoViewport viewport, PickRequest request)
        => from covered in Fault.Unless(request.Style is PickStyle.PointPick || Viewports.ContainsPixels(request.Client), RhinoReason.OutOfRange, request.Client)
           let transform = request.Style is PickStyle.PointPick ? viewport.GetPickTransform(request.Client.Location) : viewport.GetPickTransform(request.Client)
           from ray in Viewports.Sight(viewport, new Point2d(request.Client.X + request.Client.Width / 2d, request.Client.Y + request.Client.Height / 2d))
               .Filter(_ => transform.IsValid).ToFin(Fault.Of(RhinoReason.Declined, request.Client))
           select (transform, ray);

    private static IO<T> InViewport<T>(RhinoView view, RhinoViewport viewport, Option<DetailViewObject> detail, IO<T> body)
        => view switch {
            RhinoPageView page when page.ActiveViewportID != viewport.Id
                => IO.lift(() => Conversions.Present(page.ActiveDetailId))
                    .Using(_ => Viewports.Activate(page, detail.Map(static held => held.Id)) >> body, prior => Viewports.Activate(page, prior)),
            _ => body,
        };

    // --- [OBJECTS]

    public static IO<Seq<PickCapture>> Find(RhinoDoc doc, PickRequest request)
        => Within(doc, request, context =>
            from references in Scopes.Acquired(Calls.Many(() => doc.Objects.PickObjects(context), minimum: 0))
            from matching in request.Attributes == default ? IO.pure(references) : Matching(references, request.Attributes)
            from selected in request.Selection.Traverse(call => IO.lift(() => Calls.Each(matching, (reference, index) =>
                Fault.Unless(call(reference) is not 0, RhinoReason.Declined, reference.ObjectId, index)))).As()
            from captured in matching.MapM(PickCapture.Of)
            select captured);

    [Description("The nearest face under a pixel, or the nearest that is accepted, inside blocks too")]
    public static IO<Option<FaceHit>> Face(RhinoViewport viewport, System.Drawing.Point client, Func<FaceHit, bool>? accept = null)
        => Face(viewport, client, hit => Conversions.Present(accept?.Invoke(hit) is not false, hit));

    internal static IO<Option<FaceHit>> Face(RhinoViewport viewport, System.Drawing.Point client, Func<FaceHit, Option<FaceHit>> accept)
        => IO.lift(() => viewport.Bounds.Contains(client))
            .Bind(inside => inside
                ? Within(viewport, new PickRequest(client) { PickGroupsEnabled = false, SubObjectSelectionEnabled = true }, context => Faces(viewport, context, accept))
                : IO.pure(Option<FaceHit>.None)).OnMainThread;

    private static IO<Option<FaceHit>> Faces(RhinoViewport viewport, PickContext context, Func<FaceHit, Option<FaceHit>> accept)
        => (from doc in Calls.Of(() => context.View?.Document)
            from references in Scopes.Acquired(Calls.Many(() => doc.Objects.PickObjects(context), minimum: 0))
            from tolerances in Tolerances.Read(doc, Viewports.SpaceIn(viewport))
            select Nearest(context.PickLine, references, tolerances.Absolute, accept)).Bracket();

    private static Option<FaceHit> Nearest(Line line, Seq<ObjRef> references, double tolerance, Func<FaceHit, Option<FaceHit>> accept)
        => references
            .Filter(static reference => reference.GeometryComponentIndex.ComponentIndexType
                    is ComponentIndexType.InvalidType or ComponentIndexType.BrepFace or ComponentIndexType.MeshFace or ComponentIndexType.SubdFace
                    or ComponentIndexType.ExtrusionWallSurface or ComponentIndexType.ExtrusionCapSurface or ComponentIndexType.InstanceDefinitionPart)
            .Choose(static reference => Conversions.Present(reference.SelectionPoint()).Map(at => (Reference: reference, At: at)))
            .Fold((Hit: Option<FaceHit>.None, Depth: double.PositiveInfinity), (best, candidate) => {
                double depth = line.ClosestParameter(candidate.At);
                return depth < best.Depth && Optional(candidate.Reference.Object()).Exists(static found => (found.ObjectType & (FaceHit.Faced | ObjectType.InstanceReference)) is not ObjectType.None)
                    ? FaceHit.Of(candidate.Reference, candidate.At, tolerance).Bind(accept).Map(hit => (Hit: Some(hit), Depth: depth)).IfNone(best)
                    : best;
            }).Hit;

    private static IO<Seq<ObjRef>> Matching(Seq<ObjRef> references, GeometryAttributeFilter attributes)
        => use(() => new GetObject { GeometryAttributeFilter = attributes })
            .Bind(filter => references.FilterM(reference => Scopes.Acquired(Calls.Maybe(() => reference.Geometry()))
                .Map(geometry => geometry.Exists(held => Optional(reference.Object()).Exists(parent =>
                    filter.PassesGeometryAttributeFilter(parent, held, reference.GeometryComponentIndex))))))
            .Bracket();

    // --- [CHOICES]

    [Description("""
        The candidates a person takes in Rhino's menu for objects that lie over each other. None where they cancel, an empty choice where they pick elsewhere.
        Nobody is asked where only one of them shows
        """)]
    public static unsafe IO<Option<(Seq<ObjRef> Chosen, bool Asked)>> Choose(
        RhinoDoc doc, ViewportTarget viewport, System.Drawing.Point at, Seq<ObjRef> candidates, bool offersAll = false, Option<int> preferred = default)
        => IO.lift(() => Fault.Unless(Native.Available, RhinoReason.Unavailable, viewport))
            .Bind(_ => Viewports.With(doc, viewport, row => InViewport(row.View, row.Viewport, row.Pending,
                IO.lift(() => Native.Value<rhino_choice>(candidates.Count,
                        choice => Chosen(candidates.Map(static candidate => ObjectReference.Of(candidate).Lowered), at, row.View.RuntimeSerialNumber, offersAll, preferred, choice),
                        candidates).Found)
                    .Bind(found => IO.lift(found.Traverse(choice => Conversions.Known(choice.kind).Map(kind => (
                        Chosen: kind switch {
                            rhino_choice_kind.one or rhino_choice_kind.only => candidates.At(choice.index).ToSeq(),
                            rhino_choice_kind.all => candidates,
                            rhino_choice_kind.other_selection => [],
                        }, Asked: kind is not rhino_choice_kind.only))).As())))))
            .OnMainThread;

    private static unsafe rhino_status Chosen(
        Seq<rhino_object_component> rows, System.Drawing.Point at, uint view, bool offersAll, Option<int> preferred, rhino_choice* choice) {
        ReadOnlySpan<rhino_object_component> lowered = rows.AsSpan();
        fixed (rhino_object_component* candidates = lowered) {
            rhino_choice_request request = new() {
                candidates = candidates, count = (nuint)lowered.Length, at = at, view = view, preferred = Conversions.Unset(preferred), offers_all = offersAll,
            };
            return HostNative.rhino_object_choose(&request, choice);
        }
    }

    // --- [FILTERS]

    [Description("Lets every pick in Rhino take no more than these until the scope ends. What is left out limits nothing")]
    public static unsafe IO<Unit> Filter(Func<PickCandidate, bool>? accepts = null, GeometryAttributeFilter parentAttributes = default, ObjectType objectTypes = default,
        Seq<Guid> objects = default, Seq<PickStyle> styles = default) {
        return (from available in IO.lift(() => Fault.Unless(Native.Available, RhinoReason.Unavailable, nameof(Filter)))
                from registered in Optional(accepts).Match(
                    Some: predicate => Native.Register(nameof(Filter), predicate, (session, context, handle) =>
                        Registered(session, handle, new rhino_pick_filter_callbacks { @on = &Decided, released = &Native.Released, context = context })),
                    None: () => Native.Acquire(nameof(Filter), (session, handle) => Registered(session, handle, default)))
                select unit).OnMainThread;

        rhino_status Registered(rhino_session* session, rhino_handle* handle, rhino_pick_filter_callbacks callbacks) {
            ReadOnlySpan<Guid> named = objects.AsSpan();
            ReadOnlySpan<PickStyle> taken = styles.AsSpan();
            fixed (Guid* ids = named)
            fixed (PickStyle* first = taken) {
                rhino_pick_filter description = new() {
                    attributes = (uint)parentAttributes, types = objectTypes, ids = ids, id_count = (nuint)named.Length, styles = first, style_count = (nuint)taken.Length,
                };
                return HostNative.rhino_pick_filter_register(session, &description, callbacks, handle);
            }
        }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe rhino_status Decided(void* context, rhino_pick_filter_event* candidate)
        => Native.Dispatch<Func<PickCandidate, bool>>(context, accepts => {
            *candidate->accepted = accepts(new PickCandidate(in *candidate)) ? 1U : 0U;
            return rhino_status.done;
        });
}
