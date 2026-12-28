using Eto.Drawing;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.SpecialObjects;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Canvases;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class CanvasEvents {
    extension(Canvas canvas) {
        public IO<Unit> InDocument(Func<Document, IO<Unit>> attach)
            => Scopes.Attached(
                from scope in IO.env
                let subscription = new Attachment<Document>(attach)
                let open = IO.lift(() => canvas.Document).Bind(subscription.Set).OnMainThread.Scoped(Some(scope))
                from released in Scopes.Released(subscription.Set(target: null).OnMainThread)
                from changed in DocumentChanged(canvas).Within(_ => open)
                from mounted in open
                select unit).OnMainThread;

        public IO<Unit> Respond(IResponsive responsive)
            => Scopes.Acquired(
                IO.lift(() => Fault.Unless(!canvas.ResponsivesBackwards.Any(item => ReferenceEquals(item, responsive)), RhinoReason.Taken, responsive))
                    >> IO.lift(() => canvas.RegisterIResponsive(responsive)),
                _ => (IO.lift(() => canvas.PopFocus(responsive)).Map(unit) >> IO.lift(() => canvas.UnregisterIResponsive(responsive))).OnMainThread).Map(unit).OnMainThread;
    }

    internal static SelectionResult Pick(IDocumentObject owner, PointF position) {
        Document document = owner.Document;
        SelectionResult pick = new(document, position);
        pick.SetPickedObject(owner, owner is not GroupObject && (owner is not IPin
            || !document.Objects.ObjectsByDrawOrder(includeForeground: false, includeBackground: true).Any(item => ReferenceEquals(item, owner))));
        return pick;
    }

    internal static HostEvent<Unit> DocumentChanged(Canvas canvas)
        => HostEvent.Of<EventHandler, Unit>(handler => canvas.DocumentChanged += handler, handler => canvas.DocumentChanged -= handler,
            static deliver => (_, _) => deliver(unit));

    internal static IO<Unit> Follow(Canvas canvas, IO<Unit> refresh)
        => DocumentChanged(canvas).Within(_ => refresh) >> canvas.InDocument(document => ModelChanged(canvas, document).PerTurn().Within(_ => refresh));

    internal static HostEvent<Unit> ModelChanged(Canvas canvas, Document document)
        => document.Undo.Changed
            + HostEvent.Of<SolutionEventArgs>(handler => document.Solution.SolutionStarted += handler, handler => document.Solution.SolutionStarted -= handler).Signal()
            + HostEvent.Of<SolutionEventArgs>(handler => document.Solution.SolutionStopped += handler, handler => document.Solution.SolutionStopped -= handler).Signal()
            + HostEvent.Of<EventHandler, Unit>(handler => canvas.DocumentModified += handler, handler => canvas.DocumentModified -= handler,
                static deliver => (_, _) => deliver(unit))
            + HostEvent.Of<ObjectEventArgs>(handler => document.Objects.ObjectLayoutChanged += handler, handler => document.Objects.ObjectLayoutChanged -= handler).Signal()
            + HostEvent.Of<ObjectNameEventArgs>(handler => document.Objects.ObjectNameChanged += handler, handler => document.Objects.ObjectNameChanged -= handler).Signal()
            + HostEvent.Of<ObjectEventArgs>(handler => document.Objects.ObjectEnabledChanged += handler, handler => document.Objects.ObjectEnabledChanged -= handler).Signal()
            + HostEvent.Of<ObjectEventArgs>(handler => document.Objects.ObjectSelectionChanged += handler, handler => document.Objects.ObjectSelectionChanged -= handler).Signal()
            + HostEvent.Of<AfterAddObjectEventArgs>(handler => document.Objects.ObjectAdded += handler, handler => document.Objects.ObjectAdded -= handler).Signal()
            + HostEvent.Of<AfterRemoveObjectEventArgs>(handler => document.Objects.ObjectRemoved += handler, handler => document.Objects.ObjectRemoved -= handler).Signal();
}
