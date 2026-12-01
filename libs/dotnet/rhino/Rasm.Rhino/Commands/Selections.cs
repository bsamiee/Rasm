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

[Union(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record PickRegion {
    public sealed record PointPick(System.Drawing.Point Client) : PickRegion;

    public sealed record RectanglePick(Rectangle Client, bool Crossing) : PickRegion;
}

public sealed record PickRequest(ViewportTarget Viewport, PickRegion Region, PickMode PickMode, bool PickGroupsEnabled, bool SubObjectSelectionEnabled);

public sealed class PickCandidate {
    internal PickCandidate(RasmRhinoPickFilterEvent candidate) => this.candidate = candidate;

    private readonly RasmRhinoPickFilterEvent candidate;

    public Option<RhinoObject> Object => Optional(RhinoObject.FromRuntimeSerialNumber(candidate.@object));

    public ObjectType ObjectType => candidate.object_type;

    public Option<RhinoView> View => Optional(RhinoView.FromRuntimeSerialNumber(candidate.view));

    public PickStyle PickStyle => candidate.style;

    public PickMode PickMode => candidate.mode;

    public bool PickGroupsEnabled => candidate.flags.HasFlag(RasmRhinoPickFlagBits.PickGroups);

    public bool SubObjectSelectionEnabled => candidate.flags.HasFlag(RasmRhinoPickFlagBits.SubObjectSelection);
}

public sealed record PickFilterDefinition {
    public GeometryAttributeFilter GeometryAttributeFilter { get; init; }

    public Func<PickCandidate, bool> IsAcceptableCandidate { get; init; } = static _ => true;
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class PickFilter : IDisposable {
    public PickFilter(PickFilterDefinition definition) =>
        (this.definition, getter) = (definition, new Lazy<GetObject>(() => new GetObject { GeometryAttributeFilter = definition.GeometryAttributeFilter }, LazyThreadSafetyMode.None));

    private readonly PickFilterDefinition definition;
    private readonly Lazy<GetObject> getter;

    public bool Accepts(PickCandidate candidate) =>
        (definition.GeometryAttributeFilter is default(GeometryAttributeFilter) || candidate.Object.Exists(target => getter.Value.PassesGeometryAttributeFilter(target, target.Geometry, ComponentIndex.Unset)))
        && definition.IsAcceptableCandidate(candidate);

    public void Dispose() {
        if (getter.IsValueCreated)
            getter.Value.Dispose();
    }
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

    public static IO<Seq<PickCapture>> Pick(RhinoDoc doc, PickRequest request, Option<Func<ObjRef, int>> selection = default) =>
        Frustum(doc, request, context =>
            from picked in IO.lift(() => toSeq(doc.Objects.PickObjects(context)).Strict())
            from references in picked.TraverseM(static reference => use(Products.Of(() => reference))).As()
            from captured in Capture(references, selection)
            select captured);

    private static IO<Seq<PickCapture>> Capture(Seq<ObjRef> references, Option<Func<ObjRef, int>> selection) =>
        from selected in selection.TraverseM(call => IO.lift(() => Products.Each(references, (reference, index) =>
            Fault.Unless(call(reference) is not 0, RhinoReason.Declined, reference.ObjectId, index)))).As()
        from captures in references.TraverseM(PickCapture.Of).As()
        select captures;

    // --- [FILTERS]

    [SupportedOSPlatform("macos27.0")]
    public static unsafe IO<Unit> Filter(PickFilterDefinition definition) =>
        IO.lift(() => new PickFilter(definition))
            .Bind(filter => Native.Register(definition, filter, static (session, context, handle) =>
                NativeMethods.rasm_rhino_input_pick_filter_register(session, new RasmRhinoPickFilterCallbacks { on = &Decide, released = &Native.Released, context = context }, handle)))
            .Map(static _ => unit);

    [SupportedOSPlatform("macos27.0")]
    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe RasmRhinoStatus Decide(void* context, RasmRhinoPickFilterEvent* candidate) =>
        Native.Dispatch<PickFilter>(context, filter => IO.lift(() => {
            *candidate->accepted = filter.Accepts(new PickCandidate(*candidate)) ? 1U : 0U;
            return RasmRhinoStatus.Done;
        }));
}
