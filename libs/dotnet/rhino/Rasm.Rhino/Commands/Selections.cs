using System.Drawing;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.Rhino.Document.Tables;
using Rasm.Rhino.Viewport;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Input.Custom;

namespace Rasm.Rhino.Commands;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record PickRegion {
    public sealed record PointPick(System.Drawing.Point Client) : PickRegion;

    public sealed record RectanglePick(Rectangle Client, bool Crossing) : PickRegion;
}

public sealed record PickRequest(ViewportTarget Viewport, PickRegion Region, PickMode PickMode, bool PickGroupsEnabled, bool SubObjectSelectionEnabled);

public readonly ref struct PickCandidate {
    internal PickCandidate(rasm_rhino_pick_filter_event candidate) => _candidate = candidate;

    private readonly rasm_rhino_pick_filter_event _candidate;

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

public static class Selections {

    // --- [FRUSTUM]

    public static IO<T> Frustum<T>(RhinoDoc doc, PickRequest request, Func<PickContext, IO<T>> body) =>
        Viewports.With(doc, request.Viewport, row =>
            (from context in use(static () => new PickContext())
             from value in Activated(row, Picked(row, request, context, body))
             select value).Bracket());

    private static IO<T> Picked<T>(ViewportRef row, PickRequest request, PickContext context, Func<PickContext, IO<T>> body) =>
        from frame in IO.lift(() => request.Region.Switch(
            row.Viewport,
            pointPick: static (viewport, pick) => (Style: PickStyle.PointPick, Transform: viewport.GetPickTransform(pick.Client), pick.Client.X, pick.Client.Y),
            rectanglePick: static (viewport, pick) => (Style: pick.Crossing ? PickStyle.CrossingPick : PickStyle.WindowPick,
                Transform: viewport.GetPickTransform(pick.Client), X: pick.Client.X + (pick.Client.Width / 2d), Y: pick.Client.Y + (pick.Client.Height / 2d))))
        from frustum in IO.lift(() => (Found: row.Viewport.GetFrustumLine(frame.X, frame.Y, out Line worldLine), Line: worldLine))
        from line in IO.lift(Fault.Unless(frustum.Found, RhinoReason.Declined, (frame.X, frame.Y)).Map(_ => frustum.Line))
        from framed in IO.lift(() => {
            context.View = row.View;
            context.PickStyle = frame.Style;
            context.PickLine = line;
            context.PickMode = request.PickMode;
            context.PickGroupsEnabled = request.PickGroupsEnabled;
            context.SubObjectSelectionEnabled = request.SubObjectSelectionEnabled;
            context.SetPickTransform(frame.Transform);
            context.UpdateClippingPlanes();
        })
        from value in body(context)
        select value;

    private static IO<T> Activated<T>(ViewportRef row, IO<T> body) =>
        row.View is RhinoPageView page
            ? IO.lift(() => Conversions.Present(page.ActiveDetailId))
                .Bind(prior => Viewports.Activate(page, Conversions.Present(row.Viewport.ViewportType is ViewportType.DetailViewport, row.Viewport.Id)) >> body.Finally(Viewports.Activate(page, prior)))
            : body;

    // --- [PICKS]

    public static IO<Seq<PickCapture>> Pick(
        RhinoDoc doc, PickRequest request, Option<Func<ObjRef, int>> selection = default, GeometryAttributeFilter attributes = default) =>
        Frustum(doc, request, context =>
            from picked in IO.lift(() => toSeq(doc.Objects.PickObjects(context)).Strict())
            from references in picked.TraverseM(static reference => use(Products.Of(() => reference))).As()
            from matching in attributes == default ? IO.pure(references) : Matching(references, attributes)
            from captured in Capture(matching, selection)
            select captured);

    private static IO<Seq<ObjRef>> Matching(Seq<ObjRef> references, GeometryAttributeFilter attributes) =>
        (from filter in use(() => new GetObject { GeometryAttributeFilter = attributes })
         from matching in IO.lift(() => references.Filter(reference => {
             using GeometryBase? geometry = reference.Geometry();
             return geometry is not null && reference.Object() is { } parent &&
                    filter.PassesGeometryAttributeFilter(parent, geometry, reference.GeometryComponentIndex);
         }).Strict())
         select matching).Bracket();

    private static IO<Seq<PickCapture>> Capture(Seq<ObjRef> references, Option<Func<ObjRef, int>> selection) =>
        from selected in selection.TraverseM(call => IO.lift(() => Products.Each(references, (reference, index) =>
            Fault.Unless(call(reference) is not 0, RhinoReason.Declined, reference.ObjectId, index)))).As()
        from captures in references.TraverseM(PickCapture.Of).As()
        select captures;

    // --- [FILTERS]

    [SupportedOSPlatform("macos")]
    public static unsafe IO<Unit> Filter(PickFilterDefinition definition) =>
        definition.IsAcceptableCandidate.Match(
            Some: predicate => Native.Register(definition, predicate, (session, context, handle) =>
                Register(session, handle, definition, new rasm_rhino_pick_filter_callbacks { on = &Decide, released = &Native.Released, context = context })),
            None: () => Native.Acquire(definition, (session, handle) => Register(session, handle, definition, default)))
            .Map(static _ => unit);

    [SupportedOSPlatform("macos")]
    private static unsafe rasm_rhino_status Register(rasm_rhino_session* session, rasm_rhino_handle* handle, PickFilterDefinition definition, rasm_rhino_pick_filter_callbacks callbacks) {
        Guid[] ids = [.. definition.Objects];
        PickStyle[] styles = [.. definition.Styles];
        fixed (Guid* heldIds = ids)
        fixed (PickStyle* heldStyles = styles) {
            rasm_rhino_pick_filter description = new() {
                attributes = (uint)definition.ParentAttributes, types = definition.ObjectTypes,
                ids = heldIds, id_count = (nuint)ids.Length, styles = heldStyles, style_count = (nuint)styles.Length,
            };
            return NativeMethods.rasm_rhino_input_pick_filter_register(session, &description, callbacks, handle);
        }
    }

    [SupportedOSPlatform("macos")]
    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe rasm_rhino_status Decide(void* context, rasm_rhino_pick_filter_event* candidate) =>
        Native.Dispatch<Func<PickCandidate, bool>>(context, accepts => {
            *candidate->accepted = accepts(new PickCandidate(*candidate)) ? 1U : 0U;
            return rasm_rhino_status.done;
        });
}
