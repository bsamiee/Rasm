using Grasshopper2;
using Grasshopper2.Doc;
using Grasshopper2.UI;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Files;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public enum RecentPeriod {
    Today,
    Yesterday,
    ThisWeek,
    ThisMonth,
    Older,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class EditorSession {

    // --- [RECENT_FILES]

    public static IO<Seq<(RecentPeriod Period, Seq<RecentFiles.File> Files)>> Recent(TimeProvider time)
        => IO.lift(() => {
            DateTime today = time.GetLocalNow().Date;
            return toSeq(RecentFiles.GetFiles().Where(static entry => File.Exists(entry.Path))
                .GroupBy(entry => (today - TimeZoneInfo.ConvertTimeFromUtc(entry.Time, time.LocalTimeZone).Date).Days switch {
                    <= 0 => RecentPeriod.Today,
                    1 => RecentPeriod.Yesterday,
                    <= 7 => RecentPeriod.ThisWeek,
                    <= 31 => RecentPeriod.ThisMonth,
                    _ => RecentPeriod.Older,
                }).OrderBy(static group => group.Key))
                .Map(static group => (Period: group.Key, Files: toSeq(group).Strict())).Strict();
        });

    public static IO<Unit> Remember(FilePath path, RecentFiles.State state = RecentFiles.State.Unchanged)
        => IO.lift(() => Fault.Unless(path.To().AsSpan().IndexOfAny(',', '\r', '\n') < 0, RhinoReason.Invalid, path))
            .Bind(_ => IO.lift(() => RecentFiles.AddFile(path.To(), state)));

    public static IO<int> Forget(FilePath path)
        => IO.lift(() => RecentFiles.GetFiles().Count(entry => StringComparer.OrdinalIgnoreCase.Equals(entry.Path, path.To()) && RecentFiles.PurgeFile(entry.Path)));

    // --- [RECOVERY]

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
