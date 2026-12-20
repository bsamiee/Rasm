using Grasshopper2;
using Grasshopper2.Doc;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Rasm.Storage.Files;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Framework;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Persistence;

// --- [TYPES] ---------------------------------------------------------------------------

public enum RecentPeriod {
    Today,
    Yesterday,
    ThisWeek,
    ThisMonth,
    Older,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record RecentDocumentRecord(string Path, DateTime Timestamp, RecentFiles.State State);

public sealed record RecentPeriodGroup(RecentPeriod Period, Seq<RecentFiles.File> Files);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SessionCapture {

    // --- [SNAPSHOTS]

    public static string SessionPath => SessionFile.Path;

    public static IO<SessionRecord> CaptureCurrent(DocumentBag bag)
        => IO.lift(() => SessionFile.CaptureCurrent(bag)).OnMainThread;

    public static IO<bool> TrySave(SessionRecord record)
        => IO.lift(() => SessionFile.TrySave(record)).OnMainThread;

    public static IO<Option<SessionRecord>> TryLoad()
        => IO.lift(static () => Optional(SessionFile.TryLoad()));

    public static IO<Unit> TryDelete()
        => IO.lift(static () => { SessionFile.TryDelete(); });

    public static IO<SettingsFile> EditorSettings(Editor editor)
        => IO.lift(() => editor.EditorSettings).OnMainThread;

    public static IO<Option<SettingsFile>> ActiveEditorSettings()
        => IO.lift(static () => Optional(Editor.Instance).Map(static editor => editor.EditorSettings)).OnMainThread;

    // --- [LIFECYCLE]

    public static IO<bool> CaptureAndSave(DocumentBag bag)
        => CaptureCurrent(bag).Bind(TrySave);

    public static IO<Unit> BeforeQuit()
        => DocumentSync.Bag.Bind(static current => current.Filter(static _ => !Settings.SandBox).Match(
            Some: static bag => DocumentBags.FlushModifiedAutoSavesForShutdown(bag) >> CaptureAndSave(bag).Map(unit),
            None: static () => unitIO)).OnMainThread;

    public static IO<Seq<Document>> RestoreLastSession(Editor editor, Option<Opening> opening = default)
        => (from snapshot in IO.lift(static () => Settings.ReinstateSession.Value ? Optional(SessionFile.TryLoad()) : None)
            let target = opening.IfNone(static () => new Opening()) with { Bag = Some(editor.Documents) }
            from restored in snapshot.ToSeq().Bind(static record => toSeq(record.Entries))
                .Filter(static entry => entry.ParentEntryIndex < 0)
                .Choose(static entry => entry switch {
                    { WasModified: true, AutoSavePath: { Length: > 0 } autoSave } when File.Exists(autoSave)
                        => Some<GrasshopperSource>(new GrasshopperSource.Recovered(entry)),
                    { Kind: SessionEntryKind.Named, OriginalPath: { Length: > 0 } original } when File.Exists(original)
                        => FilePath.From(original).ToOption().Map<GrasshopperSource>(static file => new GrasshopperSource.OnDisk(file)),
                    _ => None,
                }).Strict().ChooseM(source => source.Open(target).Try().runFin.As().Map(static result => result.ToOption()))
            select restored).OnMainThread;
}

public static class RecentDocuments {
    public static IO<Seq<RecentFiles.File>> List() => IO.lift(static () => toSeq(RecentFiles.GetFiles()).Strict());

    public static IO<Option<RecentDocumentRecord>> GetRelevantDate(FilePath path)
        => List().Map(rows => rows.Find(entry => StringComparer.OrdinalIgnoreCase.Equals(entry.Path, path.To()))
            .Map(static entry => new RecentDocumentRecord(entry.Path, entry.Time, entry.State)));

    public static IO<Seq<RecentPeriodGroup>> GetFilesByPeriod(TimeProvider time)
        => IO.lift(() => {
            DateTime today = time.GetLocalNow().Date;
            RecentPeriod Period(RecentFiles.File entry)
                => (today - TimeZoneInfo.ConvertTimeFromUtc(entry.Time, time.LocalTimeZone).Date).Days switch {
                    <= 0 => RecentPeriod.Today,
                    1 => RecentPeriod.Yesterday,
                    <= 7 => RecentPeriod.ThisWeek,
                    <= 31 => RecentPeriod.ThisMonth,
                    _ => RecentPeriod.Older,
                };
            return toSeq(RecentFiles.GetFiles().Where(static entry => File.Exists(entry.Path)).GroupBy(Period).OrderBy(static group => group.Key))
                .Map(static group => new RecentPeriodGroup(group.Key, toSeq(group).Strict())).Strict();
        });

    // --- [MUTATIONS]

    public static IO<Unit> Add(FilePath path, RecentFiles.State state = RecentFiles.State.Unchanged)
        => IO.lift(() => Fault.Unless(path.To().AsSpan().IndexOfAny(',', '\r', '\n') < 0, RhinoReason.Invalid, path)
            .Map(_ => fun(() => RecentFiles.AddFile(path.To(), state))()));

    public static IO<int> Purge(FilePath path)
        => IO.lift(() => RecentFiles.GetFiles().Count(entry => StringComparer.OrdinalIgnoreCase.Equals(entry.Path, path.To()) && RecentFiles.PurgeFile(entry.Path)));
}

