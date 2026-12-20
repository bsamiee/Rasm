using System.ComponentModel;
using Eto.Forms;
using Grasshopper2.Doc;
using Grasshopper2.Framework;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Rasm.Storage.Files;
using Rasm.Grasshopper.Canvases;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Persistence;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.Traversals;
using Rhino;
using Rhino.FileIO;

namespace Rasm.Grasshopper.Framework;

// --- [TYPES] ---------------------------------------------------------------------------

public enum EditorVisibility {
    Closed,
    Hidden,
    Visible,
    ShuttingDown,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DocumentLink(Option<RhinoDoc> Rhino, Option<Document> Grasshopper, EditorVisibility Visibility);

public sealed record SynchronizedFrame<T>(ArchiveFrame<T> RhinoFrame, DocumentValueKey<T> GrasshopperKey)
    where T : notnull, IEquatable<T> {
    public IO<Unit> PushToGrasshopper(RhinoDoc rhino, Document grasshopper)
        => ReadRhino(rhino).Bind(value => WriteGrasshopper(grasshopper, value));

    public IO<Unit> PullFromGrasshopper(RhinoDoc rhino, Document grasshopper)
        => DocumentValues.Read(grasshopper, GrasshopperKey)
            .Bind(stored => stored.Match(Some: value => WriteRhino(rhino, value), None: static () => unitIO));

    private IO<Unit> WriteGrasshopper(Document grasshopper, T value, Updates? changes = null)
        => DocumentValues.Read(grasshopper, GrasshopperKey).Bind(current =>
            current.Exists(held => held.Equals(value)) ? unitIO
                : Writing(changes, grasshopper, DocumentValues.Write(grasshopper, GrasshopperKey, value)));

    private IO<Unit> WriteRhino(RhinoDoc rhino, T value, Updates? changes = null)
        => ReadRhino(rhino).Bind(held => held.Equals(value) ? unitIO
            : RhinoFrame.Writable(rhino) >> Writing(changes, rhino, RhinoFrame.Restore(rhino, value)));

    private static IO<Unit> Writing(Updates? changes, object source, IO<Unit> write)
        => changes is null ? write : changes.Writing(source, write);

    public IO<Unit> Follow(RhinoDoc rhino, Document grasshopper)
        => Follow(
            rhino,
            grasshopper,
            DocumentEvents.Opened.WithHeadless().In(rhino).Signal()
                + DocumentEvents.PropertiesChanged.In(rhino).Signal()
                + DocumentEvents.UndoRedone.In(rhino).Signal());

    public IO<Unit> Follow(RhinoDoc rhino, Document grasshopper, HostEvent<Unit> rhinoChanged)
        => IO.lift(static () => Ref(Option<Owned<Unit>>.None)).Bind(slot => Scopes.Replace(slot,
            from changes in Scopes.Acquired(IO.lift(() => new Updates(this, rhino, grasshopper)), static updates => updates.Close)
            let closing = DocumentEvents.Closing.WithHeadless().In(rhino).Signal() + HostEvent.Of<DocumentStateEventArgs>(
                handler => grasshopper.StateChanged += handler, handler => grasshopper.StateChanged -= handler)
                .Choose(static args => Conversions.Present(args.NewState is DocumentState.Closing or DocumentState.Closed, unit))
            from detached in closing.Within(_ => changes.Close >> Scopes.Clear(slot))
            from push in rhinoChanged.Within(_ => ReadRhino(rhino).Bind(value => changes.Queue(rhino, value)))
            from pull in DocumentValues.Changed(grasshopper, GrasshopperKey).Within(_ => DocumentValues.Read(grasshopper, GrasshopperKey)
                .Bind(stored => stored.Match(Some: value => changes.Queue(grasshopper, value), None: static () => unitIO)))
            select unit)).OnMainThread;

    private IO<T> ReadRhino(RhinoDoc rhino)
        => use(static () => new FileWriteOptions()).Bind(options => RhinoFrame.Held(rhino, options)).Bracket().OnMainThread;

    private sealed class Updates(SynchronizedFrame<T> frame, RhinoDoc rhino, Document graph) {
        private readonly Ref<(Seq<T> Pending, object? Writing, bool Open)> _state = Ref<(Seq<T> Pending, object? Writing, bool Open)>(([], null, true));

        internal IO<Unit> Close => _state.Exchange(static state => state with { Open = false }).Map(unit);

        internal IO<Unit> Writing(object source, IO<Unit> write)
            => _state.Exchange(state => state with { Writing = source })
                .Bind(state => state.Open ? write : unitIO)
                .Ensuring(_state.Exchange(static state => state with { Writing = null }));

        internal IO<Unit> Queue(object source, T value)
            => _state.Exchange(state => !state.Open || state.Pending.Last.Exists(value.Equals)
                    || ReferenceEquals(source, state.Writing) && state.Pending.Head.Exists(value.Equals)
                ? state : state with { Pending = state.Pending.Add(value) })
                .Bind(prior => prior.Open && prior.Pending.IsEmpty ? Apply(value) : unitIO).Uninterrupted;

        private IO<Unit> Apply(T value)
            => _state.ValueIO.Bind(state => state.Open && graph.State is not (DocumentState.Closing or DocumentState.Closed)
                    ? frame.WriteRhino(rhino, value, this) >> frame.WriteGrasshopper(graph, value, this) : unitIO)
                .Ensuring(atomicIO(() => _state.Swap(static state => state with { Pending = state.Open ? state.Pending.Tail : [] }))
                    .Bind(next => next.Pending.Head.Match(Some: Apply, None: static () => unitIO)));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DocumentSync {
    public static IO<DocumentLink> Current => IO.lift(static () => ReadLink(shuttingDown: false, closingSerial: None)).OnMainThread;

    public static IO<Option<DocumentBag>> Bag => IO.lift(static () => Optional(Editor.Instance?.Documents)).OnMainThread;

    public static HostEvent<DocumentLink> Links { get; } = new HostEvent<DocumentLink>(nameof(Links), Observe)
        .Distinct(static _ => unit, static link => (link.Rhino.Map(static doc => doc.RuntimeSerialNumber), link.Grasshopper.Map(static doc => doc.Identity), link.Visibility));

    private static IO<Unit> Observe(Action<DocumentLink> deliver)
        => Scopes.Owned(
            from scope in IO.env
            from state in atomIO((ShuttingDown: false, ClosingSerial: Option<uint>.None))
            let emit = IO.lift(() => {
                (bool shuttingDown, Option<uint> closingSerial) = state.Value;
                deliver(ReadLink(shuttingDown, closingSerial));
            }).OnMainThread
            let documents = new Attachment<Document>(document =>
                HostEvent.Of<DocumentStateEventArgs>(handler => document.StateChanged += handler, handler => document.StateChanged -= handler).Within(_ => emit))
            let refresh = IO.lift(static () => ActiveDocument(Editor.Instance).ValueUnsafe()).Bind(documents.Set).Scoped(Some(scope)).OnMainThread >> emit
            let editors = new Attachment<Editor>(editor => EditorEvents(editor, refresh, emit))
            let attach = IO.lift(static () => Editor.Instance is { IsDisposed: false } editor ? editor : null)
                .Bind(editors.Set).Scoped(Some(scope)).OnMainThread >> refresh
            from cleanup in Scopes.Released((documents.Set(null) >> editors.Set(null)).OnMainThread)
            from activated in DocumentEvents.Activated.Within(_ => state.SwapIO(static held => held with { ClosingSerial = None }).Map(unit) >> attach)
            from closing in DocumentEvents.Closing.Within(args => state.SwapIO(held => held with { ClosingSerial = Some(args.DocumentSerialNumber) }).Map(unit) >> emit)
            from shutdown in HostLifecycle.Closing.Within(_ => state.SwapIO(static held => held with { ShuttingDown = true }).Map(unit) >> emit)
            from ready in Readiness.Changed.Within(stage => when(stage >= LoadState.Editor, attach).As())
            from attached in attach
            select unit).Map(unit);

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

    private static IO<Unit> EditorEvents(Editor editor, IO<Unit> refresh, IO<Unit> emit)
        => from shown in HostEvent.Of<EventArgs>(handler => editor.Shown += handler, handler => editor.Shown -= handler).Within(_ => refresh)
           from focused in HostEvent.Of<EventArgs>(handler => editor.GotFocus += handler, handler => editor.GotFocus -= handler).Within(_ => emit)
           from closing in HostEvent.Of<CancelEventArgs>(handler => editor.Closing += handler, handler => editor.Closing -= handler).Within(_ => emit, Delivery.Posted)
           from closed in HostEvent.Of<EventArgs>(handler => editor.Closed += handler, handler => editor.Closed -= handler).Within(_ => refresh, Delivery.Posted)
           from resized in HostEvent.Of<EventArgs>(handler => editor.WindowStateChanged += handler, handler => editor.WindowStateChanged -= handler).Within(_ => emit)
           from canvas in CanvasEvents.DocumentChanged(editor.Canvas).Within(_ => refresh)
           from changed in DocumentBags.Changed(editor.Documents).Within(_ => refresh)
           from modified in DocumentBags.DocumentModified(editor.Documents).Within(_ => emit)
           select unit;

    private static Option<Document> ActiveDocument(Editor? editor)
        => editor is { IsDisposed: false, Documents: { Count: > 0 } bag }
            ? Optional(bag.Current).Filter(static doc => doc.State is not (DocumentState.Closing or DocumentState.Closed))
            : None;

    private static DocumentLink ReadLink(bool shuttingDown, Option<uint> closingSerial) {
        Editor? editor = Editor.Instance;
        bool Opened(RhinoDoc document) => !closingSerial.Exists(serial => serial == document.RuntimeSerialNumber);
        Option<RhinoDoc> rhino = Optional(RhinoDoc.ActiveDoc).Filter(Opened) || Optional(editor?.CurrentDocument).Filter(Opened);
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

public static class DocumentBags {

    // --- [EVENTS]

    public static HostEvent<DocumentBagEventArgs> Changed(DocumentBag bag)
        => HostEvent.Of<DocumentBagEventArgs>(handler => bag.Changed += handler, handler => bag.Changed -= handler);

    public static HostEvent<DocumentModifiedEventArgs> DocumentModified(DocumentBag bag)
        => HostEvent.Of<DocumentModifiedEventArgs>(handler => bag.DocumentModified += handler, handler => bag.DocumentModified -= handler);

    // --- [QUERIES]

    public static IO<Seq<DocumentStack>> InOpeningOrder(DocumentBag bag) => IO.lift(() => toSeq(bag.InOpeningOrder).Strict()).OnMainThread;

    public static IO<Seq<DocumentStack>> Unsaved(DocumentBag bag) => IO.lift(() => toSeq(bag.Unsaved).Strict()).OnMainThread;

    // --- [MUTATIONS]

    public static IO<Document> TryOpenDocument(DocumentBag bag, FilePath path, OpenDocumentOptions options = OpenDocumentOptions.Default)
        => IO.lift(() => {
            string fullPath = path.To();
            HashSet<Guid> prior = toHashSet(toSeq(bag.All).Map(static stack => stack.Root.Identity));
            return from opened in Fault.Unless(bag.TryOpenDocument(fullPath, options), RhinoReason.Declined, path)
                   from stack in ((options.HasFlag(OpenDocumentOptions.Detach) ? Option<DocumentStack>.None
                           : Conversions.Present(bag.Index(fullPath)).Map(index => bag[index]))
                       || toSeq(bag.All).Find(stack => !prior.Contains(stack.Root.Identity))).ToFin(Fault.Of(RhinoReason.Declined, path))
                   select stack.Head;
        }).OnMainThread;

    public static IO<bool> RegisterAcceptHandler(DocumentBag bag, Document document, Action<Document> handler)
        => IO.lift(() => bag.RegisterAcceptHandler(document, handler)).OnMainThread;

    public static IO<bool> RegisterRejectHandler(DocumentBag bag, Document document, Action<Document> handler)
        => IO.lift(() => bag.RegisterRejectHandler(document, handler)).OnMainThread;

    public static IO<Unit> FlushModifiedAutoSavesForShutdown(DocumentBag bag)
        => IO.lift(() => { bag.FlushModifiedAutoSavesForShutdown(); }).OnMainThread;
}
