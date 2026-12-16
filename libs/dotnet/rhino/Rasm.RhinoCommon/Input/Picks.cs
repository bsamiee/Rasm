using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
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

    public sealed record Area(System.Drawing.Rectangle Client, bool Crossing) : PickRegion;
}

public sealed record PickRequest(ViewportTarget Viewport, PickRegion Region, PickMode PickMode, bool PickGroupsEnabled, bool SubObjectSelectionEnabled) {
    public GeometryAttributeFilter Attributes { get; init; }
    public Option<Func<ObjRef, int>> Selection { get; init; }
}

public closed record PickChoice {
    public sealed record One(int Index, bool Alone) : PickChoice;

    public sealed record All : PickChoice;

    public sealed record OtherSelection : PickChoice;
}

public readonly ref struct PickCandidate {
    internal PickCandidate(ref readonly rasm_rhino_pick_filter_event candidate) => _candidate = ref candidate;

    private readonly ref readonly rasm_rhino_pick_filter_event _candidate;

    public Option<RhinoObject> Object => Optional(RhinoObject.FromRuntimeSerialNumber(_candidate.@object));

    public ObjectType ObjectType => _candidate.object_type;

    public Option<RhinoView> View => Optional(RhinoView.FromRuntimeSerialNumber(_candidate.view));

    public PickStyle PickStyle => _candidate.style;

    public PickMode PickMode => _candidate.mode;

    public bool PickGroupsEnabled => _candidate.flags.HasFlag(rasm_rhino_pick_flags.pick_groups);

    public bool SubObjectSelectionEnabled => _candidate.flags.HasFlag(rasm_rhino_pick_flags.sub_object_selection);

    public bool IgnoresSelection => _candidate.flags.HasFlag(rasm_rhino_pick_flags.ignore_selection);

    public bool IgnoresLayerLocking => _candidate.flags.HasFlag(rasm_rhino_pick_flags.ignore_layer_locking);

    public bool IgnoresLayerVisibility => _candidate.flags.HasFlag(rasm_rhino_pick_flags.ignore_layer_visibility);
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
        => Viewports.With(doc, request.Viewport, row => use(static () => new PickContext()).Bind(context => Activated(row, Framed(row, request, context, body))).Bracket());

    private static IO<T> Framed<T>(ViewportRef row, PickRequest request, PickContext context, Func<PickContext, IO<T>> body)
        => from frame in IO.lift<(PickStyle Style, Transform Transform, double X, double Y)>(() => request.Region switch {
            PickRegion.At { Client: var client } => (Style: PickStyle.PointPick, Transform: row.Viewport.GetPickTransform(client), X: client.X, Y: client.Y),
            PickRegion.Area { Client: var client, Crossing: var crossing } => (
                Style: crossing ? PickStyle.CrossingPick : PickStyle.WindowPick,
                Transform: row.Viewport.GetPickTransform(client),
                X: client.X + (client.Width / 2d),
                Y: client.Y + (client.Height / 2d)),
        })
           from line in IO.lift(() => Conversions.Present(row.Viewport.GetFrustumLine(frame.X, frame.Y, out Line frustum), frustum).ToFin(Fault.Of(RhinoReason.Declined, (frame.X, frame.Y))))
           from framed in IO.lift(() => Settings(row, request, frame.Style, frame.Transform, line).Iter(setting => setting(context)))
           from value in body(context)
           select value;

    private static Seq<Action<PickContext>> Settings(ViewportRef row, PickRequest request, PickStyle style, Transform transform, Line line) => [
        context => context.View = row.View,
        context => context.PickStyle = style,
        context => context.PickLine = line,
        context => context.PickMode = request.PickMode,
        context => context.PickGroupsEnabled = request.PickGroupsEnabled,
        context => context.SubObjectSelectionEnabled = request.SubObjectSelectionEnabled,
        context => context.SetPickTransform(transform),
        static context => context.UpdateClippingPlanes(),
    ];

    private static IO<T> Activated<T>(ViewportRef row, IO<T> body)
        => row.View switch {
            RhinoPageView page => IO.lift(() => Conversions.Present(page.ActiveDetailId))
                .Bind(prior => Viewports.Activate(page, Conversions.Present(row.Viewport.ViewportType is ViewportType.DetailViewport, row.Viewport.Id)).Bind(_ => body.Ensuring(Viewports.Activate(page, prior)))),
            _ => body,
        };

    // --- [PICKS]

    public static IO<Seq<PickCapture>> Find(RhinoDoc doc, PickRequest request)
        => Within(doc, request, context =>
            from picked in IO.lift(() => toSeq(doc.Objects.PickObjects(context)).Strict())
            from references in picked.MapM(static reference => use(Products.Of(() => reference)))
            from matching in request.Attributes == default ? IO.pure(references) : Matching(references, request.Attributes)
            from selected in request.Selection.Traverse(call => IO.lift(() => Products.Each(matching, (reference, index) =>
                Fault.Unless(call(reference) is not 0, RhinoReason.Declined, reference.ObjectId, index)))).As()
            from captured in matching.MapM(PickCapture.Of)
            select captured);

    private static IO<Seq<ObjRef>> Matching(Seq<ObjRef> references, GeometryAttributeFilter attributes)
        => use(() => new GetObject { GeometryAttributeFilter = attributes })
            .Bind(filter => references.MapM(reference => Products.Acquired(Products.Maybe(() => reference.Geometry()))
                .Map(geometry => geometry
                    .Bind(held => Optional(reference.Object()).Filter(parent => filter.PassesGeometryAttributeFilter(parent, held, reference.GeometryComponentIndex)))
                    .Map(_ => reference))))
            .Map(static kept => kept.Somes().Strict())
            .Bracket();

    // --- [CHOICES]

    public static unsafe IO<Option<PickChoice>> Choose(
        RhinoDoc doc, ViewportTarget viewport, System.Drawing.Point at, Seq<ObjRef> candidates, bool offersAll = false, Option<int> preferred = default)
        => Viewports.With(doc, viewport, row => IO.lift(() => Native.Value<rasm_rhino_choice>(
                candidates.Count,
                choice => Chosen(candidates.Map(static candidate => SnapReference.Of(candidate).Lowered).ToArray(), at, row.View.RuntimeSerialNumber, offersAll, preferred, choice),
                candidates)
            .Found
            .Bind(static found => found.Traverse(static choice => choice.kind switch {
                rasm_rhino_choice_kind.one => Fin.Succ<PickChoice>(new PickChoice.One(choice.index, Alone: false)),
                rasm_rhino_choice_kind.only => new PickChoice.One(choice.index, Alone: true),
                rasm_rhino_choice_kind.all => new PickChoice.All(),
                rasm_rhino_choice_kind.other_selection => new PickChoice.OtherSelection(),
                var other => Fault.Of(RhinoReason.Mismatched, other),
            }).As())));

    private static unsafe rasm_rhino_status Chosen(
        rasm_rhino_object_component[] rows, System.Drawing.Point at, uint view, bool offersAll, Option<int> preferred, rasm_rhino_choice* choice) {
        fixed (rasm_rhino_object_component* candidates = rows) {
            rasm_rhino_choice_request request = new() {
                candidates = candidates, count = (nuint)rows.Length, at = at, view = view, preferred = Conversions.Unset(preferred), offers_all = offersAll,
            };
            return HostNative.rasm_rhino_object_choose(&request, choice);
        }
    }

    // --- [FILTERS]

    public static unsafe IO<Unit> Filter(PickFilterDefinition definition)
        => definition.IsAcceptableCandidate.Match(
            Some: predicate => Native.Register(definition, predicate, (session, context, handle) =>
                Registered(session, handle, definition, new rasm_rhino_pick_filter_callbacks { on = &Decided, released = &Native.Released, context = context })),
            None: () => Native.Acquire(definition, (session, handle) => Registered(session, handle, definition, default)))
            .Map(static _ => unit);

    private static unsafe rasm_rhino_status Registered(rasm_rhino_session* session, rasm_rhino_handle* handle, PickFilterDefinition definition, rasm_rhino_pick_filter_callbacks callbacks) {
        fixed (Guid* ids = definition.Objects.AsSpan())
        fixed (PickStyle* styles = definition.Styles.AsSpan()) {
            rasm_rhino_pick_filter description = new() {
                attributes = (uint)definition.ParentAttributes,
                types = definition.ObjectTypes,
                ids = ids,
                id_count = (nuint)definition.Objects.Count,
                styles = styles,
                style_count = (nuint)definition.Styles.Count,
            };
            return HostNative.rasm_rhino_pick_filter_register(session, &description, callbacks, handle);
        }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe rasm_rhino_status Decided(void* context, rasm_rhino_pick_filter_event* candidate)
        => Native.Dispatch<Func<PickCandidate, bool>>(context, accepts => {
            *candidate->accepted = accepts(new PickCandidate(in *candidate)) ? 1U : 0U;
            return rasm_rhino_status.done;
        });
}
