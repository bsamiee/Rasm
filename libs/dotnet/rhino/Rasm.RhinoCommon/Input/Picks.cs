using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Documents;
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

// --- [MODELS] --------------------------------------------------------------------------

public closed record PickRegion {
    public sealed record At(System.Drawing.Point Client) : PickRegion;

    public sealed record Area(System.Drawing.Rectangle Client) : PickRegion {
        public bool Crossing { get; init; }
    }
}

public sealed record PickRequest(PickRegion Region) {
    public ViewportTarget Viewport { get; init; } = new ViewportTarget.Active();
    public Option<PickMode> PickMode { get; init; }
    public GeometryAttributeFilter Attributes { get; init; }
    public Option<bool> PickGroupsEnabled { get; init; }
    public Option<bool> SubObjectSelectionEnabled { get; init; }
    public Option<Func<ObjRef, int>> Selection { get; init; }
}

public closed record PickChoice {
    public sealed record One(int Index, bool Alone) : PickChoice;

    public sealed record All : PickChoice;

    public sealed record OtherSelection : PickChoice;

    internal static Fin<PickChoice> Of(rhino_choice choice)
        => Conversions.Known(choice.kind).Map<PickChoice>(kind => kind switch {
            rhino_choice_kind.one or rhino_choice_kind.only => new One(choice.index, Alone: kind is rhino_choice_kind.only),
            rhino_choice_kind.all => new All(),
            rhino_choice_kind.other_selection => new OtherSelection(),
        });
}

public readonly ref struct PickCandidate {
    internal PickCandidate(ref readonly rhino_pick_filter_event candidate) => _candidate = ref candidate;

    private readonly ref readonly rhino_pick_filter_event _candidate;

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

public sealed record PickFilterDefinition {
    public GeometryAttributeFilter ParentAttributes { get; init; }
    public ObjectType ObjectTypes { get; init; }
    public Seq<Guid> Objects { get; init; }
    public Seq<PickStyle> Styles { get; init; }
    public Option<Func<PickCandidate, bool>> IsAcceptableCandidate { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Picks {

    // --- [CONTEXTS]

    public static IO<T> Within<T>(RhinoDoc doc, PickRequest request, Func<PickContext, IO<T>> body)
        => Viewports.With(doc, request.Viewport, row =>
            InViewport(row.View, row.Viewport, row.Pending, Framed(row.View, row.Viewport, request, body))).OnMainThread;

    internal static IO<T> Within<T>(RhinoViewport viewport, PickRequest request, Func<PickContext, IO<T>> body)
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
        => (from frame in IO.lift(() => Frame(viewport, request.Region))
            from mode in request.PickMode.Match(
                Some: IO.pure,
                None: () => Scopes.Acquired(IO.lift(() => Optional(viewport.DisplayMode)))
                    .Map(static display => display.Exists(static held => held.SupportsShading) ? PickMode.Shaded : PickMode.Wireframe)
                    .Bracket())
            from context in use(static () => new PickContext())
            from configured in IO.lift(() => {
                context.View = view;
                context.PickStyle = frame.Style;
                context.PickLine = frame.Ray;
                context.PickMode = mode;
                request.PickGroupsEnabled.Iter(enabled => context.PickGroupsEnabled = enabled);
                request.SubObjectSelectionEnabled.Iter(enabled => context.SubObjectSelectionEnabled = enabled);
                context.SetPickTransform(frame.Transform);
                context.UpdateClippingPlanes();
            })
            from value in body(context)
            select value).Bracket();

    private static Fin<(PickStyle Style, Transform Transform, Line Ray)> Frame(RhinoViewport viewport, PickRegion region) {
        Fin<(PickStyle Style, Transform Transform, Line Ray)> framed = region switch {
            PickRegion.At { Client: var client } => (PickStyle.PointPick, viewport.GetPickTransform(client), viewport.ClientToWorld(client)),
            PickRegion.Area { Client: var client, Crossing: var crossing } when client.Width > 0 && client.Height > 0
                && (long)client.X + client.Width <= int.MaxValue && (long)client.Y + client.Height <= int.MaxValue
                => (crossing ? PickStyle.CrossingPick : PickStyle.WindowPick, viewport.GetPickTransform(client),
                    viewport.ClientToWorld(new Point2d(client.X + client.Width / 2d, client.Y + client.Height / 2d))),
            PickRegion.Area { Client: var client } => Fault.Of(RhinoReason.OutOfRange, client),
        };
        return framed.Bind(frame => Fault.Unless(frame.Transform.IsValid && frame.Ray.IsValid, RhinoReason.Declined, region).Map(_ => frame));
    }

    private static IO<T> InViewport<T>(RhinoView view, RhinoViewport viewport, Option<DetailViewObject> detail, IO<T> body)
        => view switch {
            RhinoPageView page when page.ActiveViewportID != viewport.Id
                => IO.lift(() => Conversions.Present(page.ActiveDetailId))
                    .Bind(prior => Viewports.Activate(page, detail.Map(static held => held.Id)).Bind(_ => body.Ensuring(Viewports.Activate(page, prior)))),
            _ => body,
        };

    // --- [PICKS]

    public static IO<Seq<PickCapture>> Find(RhinoDoc doc, PickRequest request)
        => Within(doc, request, context =>
            from references in Scopes.Acquired(Calls.Many(() => doc.Objects.PickObjects(context), minimum: 0))
            from matching in request.Attributes == default ? IO.pure(references) : Matching(references, request.Attributes)
            from selected in request.Selection.Traverse(call => IO.lift(() => Calls.Each(matching, (reference, index) =>
                Fault.Unless(call(reference) is not 0, RhinoReason.Declined, reference.ObjectId, index)))).As()
            from captured in matching.MapM(PickCapture.Of)
            select captured);

    public static IO<Option<FaceHit>> Face(RhinoViewport viewport, System.Drawing.Point client)
        => Face(viewport, client, static hit => Some(hit));

    public static IO<Option<FaceHit>> Face(RhinoViewport viewport, System.Drawing.Point client, Func<FaceHit, bool> accept)
        => Face(viewport, client, hit => Conversions.Present(accept(hit), hit));

    internal static IO<Option<FaceHit>> Face(RhinoViewport viewport, System.Drawing.Point client, Func<FaceHit, Option<FaceHit>> accept)
        => IO.lift(() => new System.Drawing.Rectangle(System.Drawing.Point.Empty, viewport.Size).Contains(client))
            .Bind(inside => inside
                ? Within(viewport, new PickRequest(new PickRegion.At(client)) { PickGroupsEnabled = false, SubObjectSelectionEnabled = true }, context => Faces(viewport, context, accept))
                : IO.pure(Option<FaceHit>.None)).OnMainThread;

    private static IO<Option<FaceHit>> Faces(RhinoViewport viewport, PickContext context, Func<FaceHit, Option<FaceHit>> accept)
        => (from doc in Calls.Of(() => context.View?.Document)
            from references in Scopes.Acquired(Calls.Many(() => doc.Objects.PickObjects(context), minimum: 0))
            let tolerance = Viewports.SpaceIn(Some(viewport)) == Space.Page ? doc.PageAbsoluteTolerance : doc.ModelAbsoluteTolerance
            select Nearest(context.PickLine, references, tolerance, accept)).Bracket();

    private const ObjectType Faced = ObjectType.Brep | ObjectType.Extrusion | ObjectType.Surface | ObjectType.Mesh | ObjectType.SubD;

    private static Option<FaceHit> Nearest(Line line, Seq<ObjRef> references, double tolerance, Func<FaceHit, Option<FaceHit>> accept)
        => references
            .Filter(static reference => reference.GeometryComponentIndex.ComponentIndexType
                    is ComponentIndexType.InvalidType or ComponentIndexType.BrepFace or ComponentIndexType.MeshFace or ComponentIndexType.SubdFace
                    or ComponentIndexType.ExtrusionWallSurface or ComponentIndexType.ExtrusionCapSurface)
            .Choose(static reference => Conversions.Present(reference.SelectionPoint()).Map(at => (Reference: reference, At: at)))
            .Fold((Hit: Option<FaceHit>.None, Depth: double.PositiveInfinity), (best, candidate) => {
                double depth = line.ClosestParameter(candidate.At);
                return depth < best.Depth && Optional(candidate.Reference.Object()).Exists(static found => (found.ObjectType & Faced) is not ObjectType.None)
                    ? FaceHit.Of(candidate.Reference, candidate.At, tolerance).Bind(accept).Map(hit => (Hit: Some(hit), Depth: depth)).IfNone(best)
                    : best;
            }).Hit;

    private static IO<Seq<ObjRef>> Matching(Seq<ObjRef> references, GeometryAttributeFilter attributes)
        => use(() => new GetObject { GeometryAttributeFilter = attributes })
            .Bind(filter => references.MapM(reference => Scopes.Acquired(Calls.Maybe(() => reference.Geometry()))
                .Map(geometry => geometry
                    .Bind(held => Optional(reference.Object()).Filter(parent => filter.PassesGeometryAttributeFilter(parent, held, reference.GeometryComponentIndex)))
                    .Map(_ => reference))))
            .Map(static kept => kept.Somes().Strict())
            .Bracket();

    // --- [CHOICES]

    public static unsafe IO<Option<PickChoice>> Choose(
        RhinoDoc doc, ViewportTarget viewport, System.Drawing.Point at, Seq<ObjRef> candidates, bool offersAll = false, Option<int> preferred = default)
        => IO.lift(() => Fault.Unless(Native.Available, RhinoReason.Unavailable, viewport))
            .Bind(_ => Viewports.With(doc, viewport, row => InViewport(row.View, row.Viewport, row.Pending,
                IO.lift(() => Native.Value<rhino_choice>(candidates.Count,
                        choice => Chosen(candidates.Map(static candidate => SnapReference.Of(candidate).Lowered), at, row.View.RuntimeSerialNumber, offersAll, preferred, choice),
                        candidates).Found)
                    .Bind(static found => IO.lift(found.Traverse(static choice => PickChoice.Of(choice)).As())))))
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

    public static unsafe IO<Unit> Filter(PickFilterDefinition definition)
        => (from available in IO.lift(() => Fault.Unless(Native.Available, RhinoReason.Unavailable, definition))
            from registered in definition.IsAcceptableCandidate.Match(
                Some: predicate => Native.Register(definition, predicate, (session, context, handle) =>
                    Registered(session, handle, definition, new rhino_pick_filter_callbacks { @on = &Decided, released = &Native.Released, context = context })),
                None: () => Native.Acquire(definition, (session, handle) => Registered(session, handle, definition, default)))
            select unit).OnMainThread;

    private static unsafe rhino_status Registered(rhino_session* session, rhino_handle* handle, PickFilterDefinition definition, rhino_pick_filter_callbacks callbacks) {
        ReadOnlySpan<Guid> objects = definition.Objects.AsSpan();
        ReadOnlySpan<PickStyle> pickStyles = definition.Styles.AsSpan();
        fixed (Guid* ids = objects)
        fixed (PickStyle* styles = pickStyles) {
            rhino_pick_filter description = new() {
                attributes = (uint)definition.ParentAttributes,
                types = definition.ObjectTypes,
                ids = ids,
                id_count = (nuint)objects.Length,
                styles = styles,
                style_count = (nuint)pickStyles.Length,
            };
            return HostNative.rhino_pick_filter_register(session, &description, callbacks, handle);
        }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe rhino_status Decided(void* context, rhino_pick_filter_event* candidate)
        => Native.Dispatch<Func<PickCandidate, bool>>(context, accepts => {
            *candidate->accepted = accepts(new PickCandidate(in *candidate)) ? 1U : 0U;
            return rhino_status.done;
        });
}
