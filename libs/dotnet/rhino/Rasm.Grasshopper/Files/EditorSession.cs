using Grasshopper2;
using Grasshopper2.Doc;
using Grasshopper2.UI;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class EditorSession {
    public static IO<Seq<SessionEntry>> Recoverable
        => Stored(static entry => entry is { WasModified: true } and not { Kind: SessionEntryKind.Unnamed, ParentEntryIndex: >= 0 } && File.Exists(entry.AutoSavePath));

    public static IO<Unit> Save
        => IO.lift(static () => Optional(Editor.Instance?.Documents).Filter(static _ => !Settings.SandBox).Traverse(static bag => {
            bag.FlushModifiedAutoSavesForShutdown();
            return Fault.Unless(SessionFile.TrySave(SessionFile.CaptureCurrent(bag)), RhinoReason.Unwritable, SessionFile.Path);
        }).As().Map(static _ => unit)).OnMainThread;

    public static IO<Seq<(SessionEntry Entry, Fin<Document> Document)>> Restore(Editor editor, Opening? opening = null)
        => Stored(static entry => Settings.ReinstateSession.Value && entry.ParentEntryIndex < 0 && (File.Exists(entry.OriginalPath) || (entry.WasModified && File.Exists(entry.AutoSavePath))))
            .Bind(entries => entries.MapM(entry => Document.Open(entry, (opening ?? new Opening()) with { Bag = Some(editor.Documents) })
                .Try().runFin.As().Map(document => (Entry: entry, Document: document)))).OnMainThread;

    private static IO<Seq<SessionEntry>> Stored(Func<SessionEntry, bool> wanted)
        => IO.lift(() => Optional(SessionFile.TryLoad()).ToSeq().Bind(static record => toSeq(record.Entries)).Filter(wanted).Strict());
}
