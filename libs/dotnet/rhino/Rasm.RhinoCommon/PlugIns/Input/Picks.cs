using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Input.Custom;

namespace Rasm.RhinoCommon.PlugIns.Input;

// --- [TYPES] ---------------------------------------------------------------------------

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

    internal Option<FaceHit> Nearest(Point3d near, double tolerance) => Of(Piece, near, tolerance);

    internal static Option<FaceHit> Of(ObjRef reference, Point3d near, double tolerance)
        => Optional(reference.Object()).Bind(found => {
            ComponentIndex component = reference.GeometryComponentIndex;
            return found switch {
                InstanceObject block => Optional(Instances.Placed(block, component).Filter(static piece => piece.Shows()).Choose(piece => Of(piece, near, tolerance))
                    .AsEnumerable().MinBy(hit => hit.At.DistanceToSquared(near))),
                ExtrusionObject extrusion when component.ComponentIndexType
                    is ComponentIndexType.InvalidType or ComponentIndexType.ExtrusionWallSurface or ComponentIndexType.ExtrusionCapSurface => Hit(extrusion.ExtrusionGeometry),
                _ => Referenced(),
            };

            Option<FaceHit> Referenced() {
                GeometryBase? geometry = reference.Face() ?? reference.Trim()?.Face ?? reference.Surface() ?? reference.SubD() ?? reference.Geometry();
                using GeometryBase? owner = Calls.Owner(geometry);
                return Hit(geometry);
            }

            Option<FaceHit> Hit(GeometryBase? geometry)
                => Optional(geometry).Bind(shape => Sampled(shape, near, tolerance, component)).Map(hit => new FaceHit(found, hit.Component, hit.Frame) { Plane = hit.Plane });
        });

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
            Extrusion extrusion => Extruded(extrusion, at, tolerance, component),
            Surface surface => OnSurface(surface, at, tolerance, component),
            Brep brep when brep.ClosestPoint(at, out Point3d _, out ComponentIndex nearest, out double u, out double v, 0d, out Vector3d _)
                    && nearest.ComponentIndexType is ComponentIndexType.BrepFace
                => OnSurface(brep.Faces[nearest.Index], u, v, tolerance, ComponentOf(component, nearest)),
            SubD subd when subd.ClosestPoint(at, out Point3d _, out SubDComponentParameter parameter)
                    && subd.Evaluate(parameter, out Point3d point, out Vector3d normal)
                => Sample(new Plane(point, normal), None, ComponentOf(component, parameter.ActiveFaceId is 0u
                    ? parameter.ComponentIndex : new ComponentIndex(ComponentIndexType.SubdFace, (int)parameter.ActiveFaceId))),
            Mesh mesh => Optional(mesh.ClosestMeshPoint(at, 0d)).Bind(hit => Meshed(mesh, hit, tolerance, component)),
            _ => None,
        };

    private static Option<(Plane Frame, Option<Plane> Plane, ComponentIndex Component)> OnSurface(
        Surface surface, Point3d at, Option<double> tolerance, ComponentIndex component)
        => surface is BrepFace face
            ? face.ClosestPointOnFace(at, out double u, out double v, 0d) ? OnSurface(face, u, v, tolerance, ComponentOf(component, face.ComponentIndex())) : None
            : surface.ClosestPoint(at, out double s, out double t) ? OnSurface(surface, s, t, tolerance, component) : None;

    private static Option<(Plane Frame, Option<Plane> Plane, ComponentIndex Component)> OnSurface(
        Surface surface, double u, double v, Option<double> tolerance, ComponentIndex component)
        => surface.FrameAt(u, v, out Plane frame)
            ? Sample(Oriented(surface, frame), tolerance.Bind(distance => surface.TryGetPlane(out Plane flat, distance)
                ? Some(Oriented(surface, flat) with { Origin = frame.Origin }) : None), component)
            : None;

    private static Option<(Plane Frame, Option<Plane> Plane, ComponentIndex Component)> Extruded(
        Extrusion extrusion, Point3d at, Option<double> tolerance, ComponentIndex component) {
        using Surface? wall = component.ComponentIndexType is ComponentIndexType.ExtrusionWallSurface ? extrusion.WallSurface(component) : null;
        return Optional(wall).Bind(held => OnSurface(held, at, tolerance, component))
            || ExtrudedFace(extrusion, at, tolerance, component)
            || (component.ComponentIndexType is ComponentIndexType.InvalidType ? OnSurface(extrusion, at, tolerance, component) : None);
    }

    private static Option<(Plane Frame, Option<Plane> Plane, ComponentIndex Component)> ExtrudedFace(
        Extrusion extrusion, Point3d at, Option<double> tolerance, ComponentIndex component) {
        using Brep? brep = extrusion.ToBrep(splitKinkyFaces: false);
        ComponentIndex face = extrusion.GetBrepFormComponentIndex(component);
        return Optional(brep).Bind(held => Sampled(face.ComponentIndexType is ComponentIndexType.BrepFace && face.Index >= 0 && face.Index < held.Faces.Count
                ? held.Faces[face.Index] : held, at, tolerance, component))
            .Map(hit => (hit.Frame, hit.Plane, component.ComponentIndexType is ComponentIndexType.InvalidType
                ? extrusion.SideOf(hit.Component).IfNone(component) : component));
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
        => picked.ComponentIndexType is ComponentIndexType.InvalidType or ComponentIndexType.BrepEdge or ComponentIndexType.BrepTrim ? nearest : picked;

    private static Plane Oriented(Surface surface, Plane plane)
        => surface is BrepFace { OrientationIsReversed: true } ? new Plane(plane.Origin, plane.YAxis, plane.XAxis) : plane;
}

public sealed record PickRequest {
    public PickStyle Style { get; }
    public System.Drawing.Rectangle Client { get; }
    public ViewportTarget Viewport { get; init; } = ViewportTarget.Active;
    public Option<PickMode> PickMode { get; init; }
    public GeometryAttributeFilter Attributes { get; init; }
    public Option<bool> PickGroupsEnabled { get; init; }
    public Option<bool> SubObjectSelectionEnabled { get; init; }
    public Option<Func<ObjRef, int>> Selection { get; init; }

    public PickRequest(System.Drawing.Point client) => (Style, Client) = (PickStyle.PointPick, new System.Drawing.Rectangle(client, System.Drawing.Size.Empty));
    public PickRequest(System.Drawing.Rectangle client, bool crossing = false) => (Style, Client) = (crossing ? PickStyle.CrossingPick : PickStyle.WindowPick, client);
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
            Viewports.InViewport(row.View, row.Viewport, row.Pending, Framed(row.View, row.Viewport, request, body))).OnMainThread;

    public static IO<T> Within<T>(RhinoViewport viewport, PickRequest request, Func<PickContext, IO<T>> body)
        => (from view in IO.lift(() => Conversions.Required(viewport.ParentView))
            from detail in IO.lift(Fin<Option<DetailViewObject>> () =>
                view is RhinoPageView page && viewport.ViewportType is ViewportType.DetailViewport && page.ActiveViewportID != viewport.Id
                    ? Viewports.Detail(page, viewport.Id).ToFin(Fault.Of(RhinoReason.Missing, viewport.Id)).Map(Some)
                    : Option<DetailViewObject>.None)
            from value in Viewports.InViewport(view, viewport, detail, Framed(view, viewport, request, body))
            select value).OnMainThread;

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

    // --- [OBJECTS]

    internal static Seq<PickCapture> Captured(GetObject getter)
        => [.. Enumerable.Range(0, getter.ObjectCount).Select(index => {
            using ObjRef reference = getter.Object(index);
            return PickCapture.Read(reference);
        })];

    public static IO<Seq<PickCapture>> Find(RhinoDoc doc, PickRequest request)
        => Within(doc, request, context =>
            from references in Scopes.Acquired(Calls.Many(() => doc.Objects.PickObjects(context), minimum: 0))
            from matching in request.Attributes == default ? IO.pure(references) : Matching(references, request.Attributes)
            from selected in request.Selection.Traverse(call => IO.lift(() => Calls.Each(matching, (reference, index) =>
                Fault.Unless(call(reference) is not 0, RhinoReason.Declined, reference.ObjectId, index)))).As()
            from captured in IO.lift(() => matching.Map(PickCapture.Read).Strict())
            select captured);

    public static IO<Option<FaceHit>> Face(RhinoViewport viewport, System.Drawing.Point client, Func<FaceHit, bool>? accept = null)
        => Face(viewport, client, hit => Conversions.Present(accept?.Invoke(hit) is not false, hit));

    internal static IO<Option<FaceHit>> Face(RhinoViewport viewport, System.Drawing.Point client, Func<FaceHit, Option<FaceHit>> accept, Option<double> tolerance = default)
        => IO.lift(() => viewport.Bounds.Contains(client))
            .Bind(inside => inside
                ? Within(viewport, new PickRequest(client) { PickGroupsEnabled = false, SubObjectSelectionEnabled = true }, context =>
                    from doc in Calls.Of(() => context.View?.Document)
                    from references in Scopes.Acquired(Calls.Many(() => doc.Objects.PickObjects(context), minimum: 0))
                    from distance in tolerance.Match(Some: IO.pure, None: () => Tolerances.Read(doc, Viewports.SpaceIn(viewport)).Map(static held => held.Absolute))
                    select Nearest(context.PickLine, references, distance, accept))
                : IO.pure(Option<FaceHit>.None)).OnMainThread;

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
        => use(() => new GetObject { GeometryAttributeFilter = attributes }).Bind(filter => references.FilterM(reference =>
            Calls.Maybe(reference.Geometry).Map(geometry => geometry.Exists(held => {
                using GeometryBase? owner = Calls.Owner(held);
                return reference.Object() is { } parent && filter.PassesGeometryAttributeFilter(parent, held, reference.GeometryComponentIndex);
            })))).Bracket();

    // --- [CHOICES]

    public static unsafe IO<Option<(Seq<ObjRef> Chosen, bool Asked)>> Choose(
        RhinoDoc doc, ViewportTarget viewport, System.Drawing.Point at, Seq<ObjRef> candidates, bool offersAll = false, Option<int> preferred = default)
        => IO.lift(() => Fault.Unless(Native.Available, RhinoReason.Unavailable, viewport))
            .Bind(_ => Viewports.With(doc, viewport, row => Viewports.InViewport(row.View, row.Viewport, row.Pending,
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
            return NativeMethods.rhino_object_choose(&request, choice);
        }
    }

    // --- [FILTERS]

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
                return NativeMethods.rhino_pick_filter_register(session, &description, callbacks, handle);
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
