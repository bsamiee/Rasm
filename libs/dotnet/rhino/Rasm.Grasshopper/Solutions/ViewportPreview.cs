using System.Collections.Generic;
using System.Runtime.Versioning;
using Eto.Drawing;
using Grasshopper2.Components;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Widgets;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Widgets;
using Rasm.Skia.Editing;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.Runtime;

namespace Rasm.Grasshopper.Solutions;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class DocumentVisibility {
    internal static bool Enabled(DocumentDisplay display)
        => display.Document.State is DocumentState.Active && display.Enabled && (display.DrawWires || display.DrawMeshes);

    internal static bool IsDrawn(IDocumentObject owner, DocumentDisplay display)
        => ReferenceEquals(owner.Document, display.Document) && Enabled(display) && owner.Activity is ObjectActivity.Enabled
            && (display.OnlySelected ? owner.Selected : owner.Display is ObjectDisplay.Visible);
}

public static class ViewportPreview {
    private readonly record struct DrawPass(nint Pipeline, int Render, int Eye, uint Projection, uint? Serial);
    private sealed record Observation(PreviewFrame? Ready = null, DrawPass? Entered = null, bool Drawn = false);

    private sealed record PreviewOwner(
        IDocumentObject Owner, ObjectSolutionState? State, DisplayCache? Cache, ObjectDisplayStyle Style, Grasshopper2.Types.Colour.Colour? ColourOverride,
        bool Selected, Seq<PreviewOwner> Parameters, HashMap<Guid, Color> Overrides, HashMap<string, Option<HashMap<Key, WidgetPresentation>>> Receipts) {
        internal bool Ready => Parameters.ForAll(static parameter => parameter.Ready) && ((State?.Data, Cache) switch {
            (null, _) => true,
            ( { } data, _) when Owner is IDeclaredHost && data.CustomData.Get(nameof(ComponentRun.Ready), out bool accepted) && !accepted => false,
            _ when !Owner.DisplayCapable => true,
            ( { } data, { } cache) => ReferenceEquals(cache.Object, Owner) && cache.Solution == data.Id,
            (_, null) => Owner is not (IDeclaredHost or AbstractParameter),
        });

        internal static PreviewOwner Of(IDocumentObject owner)
            => new(owner, owner.State is { Data.Id.IsValid: true } state ? state : null, (owner as ActiveObject)?.DisplayCache,
                owner.DisplayStyle, (owner as IParameter)?.ColourOverride, owner.Selected,
                owner is Component component ? toSeq(DisplayParameters(component)).Map(Of).Strict() : [],
                owner is IDeclaredHost { Host.Widgets.IsEmpty: false } host ? WidgetPreview.ColoursOf(host.Host.Owner) : [],
                owner is IDeclaredHost declared ? declared.Host.Widgets.Map(static widget => widget.Receipts) : []);
    }

    private sealed record PreviewFrame(Guises Guises, DisplayRules Rules, bool Wires, bool Faces, bool OnlySelected, Seq<PreviewOwner> Owners);

    // --- [FRAMING]

    public static IO<Option<BoundingBox>> Bounds(Document document, RhinoDoc model, Guid viewport, bool selectedOnly = false)
        => IO.lift(() => Fault.Unless(Visible(document, model), RhinoReason.Unavailable, viewport)).OnMainThread
            >> BoundsOf(document, model, viewport, selectedOnly).Map(Conversions.Present);

    public static IO<Seq<Guid>> Frame(Document document, RhinoDoc model, ViewportSet targets, bool selectedOnly = false)
        => IO.lift(() => Fault.Unless(Visible(document, model), RhinoReason.Unavailable, document.Identity)).OnMainThread
            >> Viewports.Edit(model, targets, row => Framed(document, model, row.Viewport, selectedOnly), new Redraw.AllViews(Deferred: true));

    private static IO<Unit> Framed(Document document, RhinoDoc model, RhinoViewport viewport, bool selectedOnly)
        => from space in IO.lift(() => Fault.Unless(Viewports.SpaceIn(Some(viewport)) == Space.Model, RhinoReason.Unsupported, viewport.Id))
           from box in BoundsOf(document, model, viewport.Id, selectedOnly)
           from valid in IO.lift(Fault.Unless(box.IsValid, RhinoReason.Nothing, viewport.Id))
           from framed in box.Diagonal.IsTiny()
               ? IO.lift(() => viewport.SetCameraTarget(box.Center, updateCameraLocation: true))
               : Calls.Accepted(() => viewport.ZoomBoundingBox(box))
           select unit;

    private static IO<BoundingBox> BoundsOf(Document document, RhinoDoc model, Guid viewport, bool selectedOnly)
        => IO.lift(() => document.Objects.DisplayableObjects()
            .Where(owner => DocumentVisibility.IsDrawn(owner, document.Display) && (!selectedOnly || owner.Selected))
            .FoldM(BoundingBox.Empty, (bounds, owner) => (owner is Component component and IDeclaredHost declared
                ? declared.Host.Widgets.Values.FoldM(
                    toSeq(DisplayParameters(component)).Fold(component.DisplayCache?.Clipping ?? BoundingBox.Empty,
                        static (box, parameter) => BoundingBox.Union(box, parameter.DisplayBounds())),
                    (current, widget) => widget.BoundsIn(model, viewport).Map(next => BoundingBox.Union(current, next)))
                : IO.pure(owner.DisplayBounds())).Map(next => BoundingBox.Union(bounds, next)))).Flatten().OnMainThread;

    // --- [PRESENTATION]

    public static IO<ViewportRef> Present(
        TimeProvider clock, Document document, SolutionReport solution, RhinoDoc model, ViewportTarget target, TimeSpan timeout)
        => from valid in IO.lift(() => Fault.Unless(timeout > TimeSpan.Zero, RhinoReason.OutOfRange, timeout))
           from accepted in IO.lift(solution.Valid)
           from view in Viewports.Resolve(model, target)
           from drawn in Drawn(clock, document, accepted.Id, model, view, timeout)
           select view;

    public static IO<ViewportRef> Present(
        TimeProvider clock, Document document, SolutionReport solution, RhinoDoc model, ViewportTarget target, NodaTime.Duration timeout)
        => Present(clock, document, solution, model, target, timeout.ToTimeSpan());

    public static IO<ViewportRef> Present(
        TimeProvider clock, Document document, SolutionReport solution, RhinoDoc model, ViewportTarget target, CameraView camera, TimeSpan timeout, bool record = false)
        => CameraPlayer.Show(model, target, camera, record) >> Present(clock, document, solution, model, target, timeout);

    public static IO<ViewportRef> Present(
        TimeProvider clock, Document document, SolutionReport solution, RhinoDoc model, ViewportTarget target, CameraView camera, NodaTime.Duration timeout, bool record = false)
        => Present(clock, document, solution, model, target, camera, timeout.ToTimeSpan(), record);

    public static IO<ViewportRef> Present(
        TimeProvider clock, Document document, SolutionReport solution, RhinoDoc model, ViewportTarget target, AnimationFrame frame, CameraTrack track, TimeSpan timeout, bool record = false)
        => IO.lift(() => frame.Camera(track)).Bind(camera => Present(clock, document, solution, model, target, camera, timeout, record));

    public static IO<ViewportRef> Present(
        TimeProvider clock, Document document, SolutionReport solution, RhinoDoc model, ViewportTarget target, AnimationFrame frame, CameraTrack track, NodaTime.Duration timeout, bool record = false)
        => Present(clock, document, solution, model, target, frame, track, timeout.ToTimeSpan(), record);

    private static IO<Unit> Drawn(TimeProvider clock, Document document, SolutionId solution, RhinoDoc model, ViewportRef view, TimeSpan timeout)
        => (from visible in IO.lift(() => Active(document, solution, model)).OnMainThread
            from reached in IO.lift(static () => new TaskCompletionSource<Fin<Unit>>(TaskCreationOptions.RunContinuationsAsynchronously))
            let viewport = view.Id
            let viewSerial = view.View.RuntimeSerialNumber
            let serial = model.RuntimeSerialNumber
            from pending in atomIO(new Observation())
            from notify in MainLoop.Mailbox<Unit, Unit>(_ => Observed(document, solution, model, view, pending, reached))
            from started in HostEvent.Of<DrawEventArgs>(static handler => DisplayPipeline.PreDrawObjects += handler,
                    static handler => DisplayPipeline.PreDrawObjects -= handler, mainThread: true)
                .Choose(args => Serving(args, serial, view, reached))
                .Subscribe(pass => ignore(Advanced(document, pending, pass, entering: true)))
            from observed in HostEvent.Of<DrawEventArgs>(static handler => DisplayPipeline.DrawForeground += handler,
                    static handler => DisplayPipeline.DrawForeground -= handler, mainThread: true)
                .Choose(args => Serving(args, serial, view, reached))
                .Choose(pass => Conversions.Present(Advanced(document, pending, pass, entering: false).Drawn, unit))
                .Within(_ => notify(unit, unit))
            from retired in (DocumentEvents.Closing.In(model).Signal()
                    + HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Destroy += handler, static handler => RhinoView.Destroy -= handler)
                        .Choose(args => Conversions.Present(args.View.RuntimeSerialNumber == viewSerial, unit))
                    + HostEvent.Of<DocumentStateEventArgs>(handler => document.StateChanged += handler, handler => document.StateChanged -= handler)
                        .Choose(args => Conversions.Present(args.NewState is not DocumentState.Active, unit)))
                .Subscribe(_ => ignore(reached.TrySetResult(Fault.Of(RhinoReason.Unavailable, (solution, serial, viewport)))))
            from queued in MainLoop.Idle.Within(_ => pending.SwapIO(static held => held.Entered is null ? held : new(held.Ready)).Map(unit)
                >> notify(unit, unit))
            from requested in notify(unit, unit)
            from presented in Session.Waited(token => reached.Task.WaitAsync(timeout, clock, token))
                .Ensuring(IO.lift(() => ignore(reached.TrySetResult(Errors.Cancelled))))
                .MapFail(error => error.Is(Errors.TimedOut) ? Fault.Of(RhinoReason.Unfinished, (solution, serial, viewport)) : error)
            from accepted in IO.lift(presented)
            select unit).Bracket().OnMainThread;

    private static Option<DrawPass> Serving(DrawEventArgs args, uint model, ViewportRef view, TaskCompletionSource<Fin<Unit>> reached) {
        DisplayPipeline pipeline = args.Display;
        return !RhinoApp.IsOnMainThread || args.Viewport is not { } port || port.Id != view.Id
            || (args.RhinoDoc ?? port.ParentView?.Document)?.RuntimeSerialNumber != model
            || (port.ParentView is { } parent && parent.RuntimeSerialNumber != view.View.RuntimeSerialNumber)
            || pipeline.NestLevel != (view.Detail.IsSome ? 1 : 0) || pipeline.IsDynamicDisplay || pipeline.IsShadowPrepass
            || pipeline.IsInViewCapture || pipeline.IsPrinting || pipeline.IsInTiledDraw(out _, out _)
            ? None : Live(port);

        Option<DrawPass> Live(RhinoViewport viewport) {
            nint identity = Interop.NativeNonConstPointer(pipeline);
            DrawPass pass = new(identity, pipeline.RenderPass, pipeline.StereoProjection, viewport.ChangeCounter, Serial: null);
            return view.Detail.IsNone && identity != Interop.NativeNonConstPointer(view.View.DisplayPipeline) ? None : Native.Available
                ? Presented(pipeline, viewport.Id).Match(
                    Succ: serial => serial.Map(drawn => pass with { Serial = drawn }),
                    Fail: error => ignore(reached.TrySetResult(error)).Return(Option<DrawPass>.None))
                : Some(pass);
        }
    }

    [SupportedOSPlatform("macos")]
    private static Fin<Option<uint>> Presented(DisplayPipeline pipeline, Guid viewport)
        => MetalFrame.Read(pipeline, RhinoMath.ZeroTolerance).RunSafe()
            .Map(frame => Conversions.Present(frame.Viewport == viewport && !frame.RequiresCompleteDraw && !frame.Auxiliary
                && !frame.OverlayRedraw && !frame.Printing && !frame.ViewCapture, frame.Serial));

    private static Observation Advanced(Document document, Atom<Observation> pending, DrawPass pass, bool entering) {
        Observation prior = pending.Value;
        Observation next = prior switch {
            { Ready: null } => prior,
            _ when !entering && prior.Entered != pass => new(prior.Ready),
            _ when prior.Ready != Sampled(document) => new(),
            _ => new(prior.Ready, entering ? pass : null, Drawn: !entering),
        };
        return pending.Swap(held => ReferenceEquals(held, prior) ? next : held);
    }

    private static PreviewFrame Sampled(Document document) {
        DocumentDisplay display = document.Display;
        return new(display.Guises ?? Defaults.UserDefault, display.CurrentRuleSet, display.DrawWires, display.DrawMeshes, display.OnlySelected,
            toSeq(document.Objects.DisplayableObjects().Where(owner => DocumentVisibility.IsDrawn(owner, display)))
                .Map(PreviewOwner.Of).Strict());
    }

    private static IO<Unit> Observed(Document document, SolutionId solution, RhinoDoc model, ViewportRef view, Atom<Observation> pending,
        TaskCompletionSource<Fin<Unit>> reached)
        => IO.lift(() => reached.Task.IsCompleted).Bind(done => done ? unitIO : (
            from current in IO.lift(() => Active(document, solution, model))
            let prior = pending.Value
            let observed = Sampled(document)
            let ready = document.Solution.State is { CurrentlyRunning: null, MostRecentlyCompleted.Phase: SolutionPhase.Completed }
                && observed.Owners.ForAll(static owner => owner.Ready)
            from shown in ready
                ? observed.Owners.Choose(static row => row is { Owner: IDeclaredHost declared, State: { } state }
                    ? Some((declared.Host, State: state)) : None)
                    .ForAllM(row => row.Host.PreviewReady(document, row.State, model.RuntimeSerialNumber, view.Id))
                : IO.pure(value: false)
            from handled in IO.lift(() => Active(document, solution, model).Map(_ => {
                bool live = shown && observed == Sampled(document);
                return (reached.Task.IsCompleted || !ReferenceEquals(prior, pending.Value), live && prior.Drawn && prior.Ready == observed) switch {
                    (true, _) => unit,
                    (false, true) => ignore(reached.TrySetResult(unit)),
                    (false, false) => ignore(pending.Swap(_ => new(live ? observed : null))).Return(ready ? fun(view.View.Redraw)() : unit),
                };
            })).OnMainThread
            select handled).OnMainThread.Catch(error => IO.lift(() => ignore(reached.TrySetResult(error)))).As());

    private static Fin<Unit> Active(Document document, SolutionId solution, RhinoDoc model)
        => from current in Fault.Unless(document.Solution.State.RelevantId == solution, RhinoReason.Mismatched, solution)
           from active in Fault.Unless(Visible(document, model), RhinoReason.Unavailable, solution)
           select unit;

    // --- [VISIBILITY]

    private static bool Visible(Document document, RhinoDoc model)
        => !model.IsClosing && !model.IsHeadless && DocumentVisibility.Enabled(document.Display);

    private static IEnumerable<IParameter> DisplayParameters(Component component) {
        (IEnumerable<IParameter> inputs, IEnumerable<IParameter> outputs) = component switch {
            ModularComponent { ModularInputs: null } => ([], []),
            ModularComponent modular => (modular.ModularInputs.VisibleParameters, modular.ModularOutputs.VisibleParameters),
            _ => (component.Parameters.Inputs, component.Parameters.Outputs),
        };
        return inputs.Where(static parameter => parameter.Inputs.Count is 0).Concat(outputs)
            .Where(static parameter => parameter is { Activity: ObjectActivity.Enabled, Display: ObjectDisplay.Visible });
    }
}
