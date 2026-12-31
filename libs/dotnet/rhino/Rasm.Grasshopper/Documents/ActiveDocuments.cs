using System.ComponentModel;
using Eto.Forms;
using Grasshopper2.Doc;
using Grasshopper2.Framework;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Rasm.Grasshopper.Canvases;
using Rasm.Grasshopper.PlugIns;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Events;
using Rasm.Traversals;
using Rhino;

namespace Rasm.Grasshopper.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

public enum EditorVisibility {
    Closed,
    Hidden,
    Visible,
    ShuttingDown,
}

public sealed record ActiveDocuments(Option<RhinoDoc> Rhino, Option<Document> Grasshopper, EditorVisibility Visibility) {
    public static HostEvent<ActiveDocuments> Changed { get; } = new HostEvent<ActiveDocuments>(nameof(Changed), Observe)
        .Distinct(static _ => unit, static open => (open.Rhino.Map(static doc => doc.RuntimeSerialNumber), open.Grasshopper.Map(static doc => doc.Identity), open.Visibility));

    public static IO<ActiveDocuments> Current => IO.lift(static () => Read(shuttingDown: false, closingSerial: None)).OnMainThread;

    private static IO<Unit> Observe(Action<ActiveDocuments> deliver)
        => Scopes.Owned(
            from scope in IO.env
            from state in atomIO((ShuttingDown: false, ClosingSerial: Option<uint>.None))
            let emit = IO.lift(() => {
                (bool shuttingDown, Option<uint> closingSerial) = state.Value;
                deliver(Read(shuttingDown, closingSerial));
            }).OnMainThread
            let documents = new Attachment<Document>(document =>
                HostEvent.Of<DocumentStateEventArgs>(handler => document.StateChanged += handler, handler => document.StateChanged -= handler).Within(_ => emit))
            let refresh = IO.lift(static () => ActiveDocument(Editor.Instance).ValueUnsafe()).Bind(documents.Set).Scoped(Some(scope)).OnMainThread >> emit
            let editors = new Attachment<Editor>(editor => EditorEvents(editor, refresh, emit))
            let attach = IO.lift(static () => Editor.Instance is { IsDisposed: false } editor ? editor : null)
                .Bind(editors.Set).Scoped(Some(scope)).OnMainThread >> refresh
            from cleanup in Scopes.Released((documents.Set(target: null) >> editors.Set(target: null)).OnMainThread)
            from activated in DocumentEvents.Activated.Within(_ => state.SwapIO(static held => held with { ClosingSerial = None }).Map(unit) >> attach)
            from closing in DocumentEvents.Closing.Within(args => state.SwapIO(held => held with { ClosingSerial = Some(args.DocumentSerialNumber) }).Map(unit) >> emit)
            from shutdown in ApplicationEvents.Closing.Within(_ => state.SwapIO(static held => held with { ShuttingDown = true }).Map(unit) >> emit)
            from ready in InstalledPlugins.Changed.Within(change => when(change.Event is PluginEvent.Stage && change.Stage >= LoadState.Editor, attach).As())
            from attached in attach
            select unit).Map(unit);

    private static IO<Unit> EditorEvents(Editor editor, IO<Unit> refresh, IO<Unit> emit)
        => from shown in HostEvent.Of<EventArgs>(handler => editor.Shown += handler, handler => editor.Shown -= handler).Within(_ => refresh)
           from focused in HostEvent.Of<EventArgs>(handler => editor.GotFocus += handler, handler => editor.GotFocus -= handler).Within(_ => emit)
           from closing in HostEvent.Of<CancelEventArgs>(handler => editor.Closing += handler, handler => editor.Closing -= handler).Within(_ => emit, Delivery.Posted)
           from closed in HostEvent.Of<EventArgs>(handler => editor.Closed += handler, handler => editor.Closed -= handler).Within(_ => refresh, Delivery.Posted)
           from resized in HostEvent.Of<EventArgs>(handler => editor.WindowStateChanged += handler, handler => editor.WindowStateChanged -= handler).Within(_ => emit)
           from canvas in CanvasOperations.DocumentChanged(editor.Canvas).Within(_ => refresh)
           from changed in HostEvent.Of<DocumentBagEventArgs>(handler => editor.Documents.Changed += handler, handler => editor.Documents.Changed -= handler).Within(_ => refresh)
           from modified in HostEvent.Of<DocumentModifiedEventArgs>(
               handler => editor.Documents.DocumentModified += handler, handler => editor.Documents.DocumentModified -= handler).Within(_ => emit)
           select unit;

    private static Option<Document> ActiveDocument(Editor? editor)
        => editor is { IsDisposed: false, Documents: { Count: > 0 } bag }
            ? Optional(bag.Current).Filter(static doc => doc.State is not (DocumentState.Closing or DocumentState.Closed))
            : None;

    private static ActiveDocuments Read(bool shuttingDown, Option<uint> closingSerial) {
        Editor? editor = Editor.Instance;
        bool Opened(RhinoDoc document) => !closingSerial.Exists(serial => serial == document.RuntimeSerialNumber);
        Option<RhinoDoc> rhino = Optional(RhinoDoc.ActiveDoc).Filter(Opened);
        Option<Document> grasshopper = ActiveDocument(editor);
        EditorVisibility visibility = (shuttingDown, editor) switch {
            (true, _) => EditorVisibility.ShuttingDown,
            (_, null or { IsDisposed: true }) => EditorVisibility.Closed,
            (_, { Visible: false } or { WindowState: WindowState.Minimized }) => EditorVisibility.Hidden,
            _ => EditorVisibility.Visible,
        };
        return new(rhino, grasshopper, visibility);
    }
}

internal sealed class Attachment<T>(Func<T, IO<Unit>> open) where T : class {
    private sealed record Mount(T? Target, Owned<Unit>? Work = null);

    private readonly Ref<Mount> _active = Ref(new Mount(Target: null));

    internal IO<Unit> Set(T? target)
        => IO.lift(() => new Mount(target)).Bind(next => _active.Exchange(held => ReferenceEquals(held.Target, target) ? held : next)
            .Bind(prior => ReferenceEquals(prior.Target, target) ? unitIO
                : ((prior.Work?.Release ?? unitIO) >> Open(next))
                    .Ensuring(result => result.IsFail
                        ? _active.Exchange(held => ReferenceEquals(held, next) ? new Mount(Target: null) : held).Map(unit)
                        : unitIO))).Uninterrupted;

    private IO<Unit> Open(Mount next)
        => IO.lift(() => ReferenceEquals(_active.Value, next) ? next.Target : null).Bind(target => target is null ? unitIO
            : Scopes.Owned(IO.lift(() => open(target)).Flatten()).Bind(work =>
                _active.Exchange(held => ReferenceEquals(held, next) ? next with { Work = work } : held)
                    .Bind(prior => ReferenceEquals(prior, next) ? unitIO : work.Release)));
}
