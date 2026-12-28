using Grasshopper2.Doc;
using Grasshopper2.UI;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.Grasshopper.Documents;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DocumentSync {
    public static IO<Option<DocumentBag>> Bag => IO.lift(static () => Optional(Editor.Instance?.Documents)).OnMainThread;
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
        => IO.lift(bag.FlushModifiedAutoSavesForShutdown).OnMainThread;
}
