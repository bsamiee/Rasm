using System.ComponentModel;
using Eto.Forms;
using Grasshopper2.Doc;
using Grasshopper2.Framework;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Rasm.Storage.Files;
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
        => from value in ReadRhino(rhino)
           from current in DocumentValues.Read(grasshopper, GrasshopperKey)
           from written in when(!current.Exists(held => held.Equals(value)), DocumentValues.Write(grasshopper, GrasshopperKey, value)).As()
           select unit;

    public IO<Unit> PullFromGrasshopper(RhinoDoc rhino, Document grasshopper)
        => from writable in RhinoFrame.Writable(rhino)
           from stored in DocumentValues.Read(grasshopper, GrasshopperKey)
           from restored in stored.Traverse(value =>
               ReadRhino(rhino).Bind(held => when(!held.Equals(value), RhinoFrame.Restore(rhino, value)).As())).As()
           select unit;

    public IO<Unit> Follow(RhinoDoc rhino, Document grasshopper)
        => Follow(
            rhino,
            grasshopper,
            DocumentEvents.Opened.WithHeadless().In(rhino).Signal()
                + DocumentEvents.PropertiesChanged.In(rhino).Signal()
                + DocumentEvents.UndoRedone.In(rhino).Signal());

    public IO<Unit> Follow(RhinoDoc rhino, Document grasshopper, HostEvent<Unit> rhinoChanged)
        => Scopes.Owned(
            from changes in Scopes.Acquired(IO.lift(() => new Updates(grasshopper)), static updates => IO.lift(updates.Close))
            from rhinoClosed in DocumentEvents.Closing.WithHeadless().In(rhino).Subscribe(_ => changes.Close())
            from grasshopperClosed in HostEvent.Of<DocumentStateEventArgs>(
                handler => grasshopper.StateChanged += handler, handler => grasshopper.StateChanged -= handler)
                .Choose(static args => Conversions.Present(args.NewState is DocumentState.Closing or DocumentState.Closed, unit)).Subscribe(_ => changes.Close())
            from push in rhinoChanged.Within(_ => changes.Queue(PushToGrasshopper(rhino, grasshopper)))
            from pull in DocumentValues.Changed(grasshopper, GrasshopperKey).Within(_ => changes.Queue(PullFromGrasshopper(rhino, grasshopper)))
            select unit).Map(unit);

    private IO<T> ReadRhino(RhinoDoc rhino)
        => use(static () => new FileWriteOptions()).Bind(options => RhinoFrame.Held(rhino, options)).Bracket().OnMainThread;

    private sealed class Updates(Document document) {
        private readonly Ref<Option<Seq<IO<Unit>>>> _pending = Ref(Option<Seq<IO<Unit>>>.None);
        private readonly Atom<bool> _alive = Atom(value: true);

        internal void Close() => ignore(_alive.Swap(static _ => false));

        internal IO<Unit> Queue(IO<Unit> work)
            => _pending.Exchange(queue => Some(queue.IfNone([]).Add(work))).Bind(prior => prior.IsSome ? unitIO : Drain).Uninterrupted;

        private IO<Unit> Drain
            => _pending.Exchange(static state => state.Filter(static queue => !queue.IsEmpty).Map(static queue => queue.Tail))
                .Bind(prior => prior.Bind(static queue => queue.Head).Match(
                    Some: work => IO.lift(() => _alive.Value && document.State is not (DocumentState.Closing or DocumentState.Closed))
                        .Bind(active => active ? work : unitIO).Ensuring(Drain),
                    None: static () => unitIO));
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
            from editors in IO.lift(static () => Ref(Option<Owned<Editor>>.None))
            from documents in IO.lift(static () => Ref(Option<Owned<Document>>.None))
            from cleanup in Scopes.Released(Scopes.Clear(documents) >> Scopes.Clear(editors))
            let emit = IO.lift(() => {
                (bool shuttingDown, Option<uint> closingSerial) = state.Value;
                deliver(ReadLink(shuttingDown, closingSerial));
            }).OnMainThread
            let refresh = IO.lift(static () => ActiveDocument(Editor.Instance))
                .Bind(active => Watch(documents, active, document =>
                    HostEvent.Of<DocumentStateEventArgs>(handler => document.StateChanged += handler, handler => document.StateChanged -= handler).Within(_ => emit)))
                .Scoped(Some(scope)).OnMainThread >> emit
            let attach = IO.lift(static () => Optional(Editor.Instance).Filter(static editor => !editor.IsDisposed))
                .Bind(current => Watch(editors, current, editor => EditorEvents(editor, refresh, emit))).Scoped(Some(scope)).OnMainThread >> refresh
            from activated in DocumentEvents.Activated.Within(_ => state.SwapIO(static held => held with { ClosingSerial = None }).Map(unit) >> attach)
            from closing in DocumentEvents.Closing.Within(args => state.SwapIO(held => held with { ClosingSerial = Some(args.DocumentSerialNumber) }).Map(unit) >> emit)
            from shutdown in HostLifecycle.Closing.Within(_ => state.SwapIO(static held => held with { ShuttingDown = true }).Map(unit) >> emit)
            from ready in Readiness.Changed.Within(stage => when(stage >= LoadState.Editor, attach).As())
            from attached in attach
            select unit).Map(unit);

    private static IO<Unit> Watch<T>(Ref<Option<Owned<T>>> slot, Option<T> target, Func<T, IO<Unit>> listen) where T : class
        => target.Match(
            Some: current => slot.Value.Exists(held => ReferenceEquals(held.Value, current))
                ? unitIO : Scopes.Replace(slot, listen(current).Map(_ => current)).Map(unit),
            None: () => Scopes.Clear(slot));

    private static IO<Unit> EditorEvents(Editor editor, IO<Unit> refresh, IO<Unit> emit)
        => from shown in HostEvent.Of<EventArgs>(handler => editor.Shown += handler, handler => editor.Shown -= handler).Within(_ => refresh)
           from focused in HostEvent.Of<EventArgs>(handler => editor.GotFocus += handler, handler => editor.GotFocus -= handler).Within(_ => emit)
           from closing in HostEvent.Of<CancelEventArgs>(handler => editor.Closing += handler, handler => editor.Closing -= handler).Within(_ => emit, Delivery.Posted)
           from closed in HostEvent.Of<EventArgs>(handler => editor.Closed += handler, handler => editor.Closed -= handler).Within(_ => refresh, Delivery.Posted)
           from resized in HostEvent.Of<EventArgs>(handler => editor.WindowStateChanged += handler, handler => editor.WindowStateChanged -= handler).Within(_ => emit)
           from canvas in HostEvent.Of<EventHandler, Unit>(handler => editor.Canvas.DocumentChanged += handler, handler => editor.Canvas.DocumentChanged -= handler,
               static next => (_, _) => next(unit)).Within(_ => refresh)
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
