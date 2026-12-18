using Grasshopper2;
using Grasshopper2.Doc;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Rasm.Data.Files;
using Rasm.Grasshopper.Documents;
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
        => IO.lift(static () => Optional(Editor.Instance?.Documents)).OnMainThread
            .Bind(static bag => bag.Traverse(static held =>
                IO.lift(() => {
                    if (!Settings.SandBox) {
                        held.FlushModifiedAutoSavesForShutdown();
                        SessionRecord snapshot = SessionFile.CaptureCurrent(held);
                        _ = SessionFile.TrySave(snapshot);
                    }
                }).OnMainThread).As())
            .Map(unit);

    public static IO<Seq<Document>> RestoreLastSession(Editor editor, Option<Opening> opening = default)
        => (from enabled in IO.lift(static () => Settings.ReinstateSession.Value)
            from bag in IO.lift(() => editor.Documents)
            from restored in enabled
                ? TryLoad().Bind(record => record.Match(
                    None: static () => IO.pure(Seq<Document>()),
                    Some: snapshot => {
                        Opening target = opening.IfNone(static () => new Opening()) with { Bag = Some(bag) };
                        Seq<GrasshopperSource> sources = toSeq(snapshot.Entries)
                            .Filter(static entry => entry.ParentEntryIndex < 0)
                            .Choose(static entry => entry switch {
                                { WasModified: true, AutoSavePath: { Length: > 0 } autoSave } when File.Exists(autoSave)
                                    => Some<GrasshopperSource>(new GrasshopperSource.Recovered(entry)),
                                { Kind: SessionEntryKind.Named, OriginalPath: { Length: > 0 } original } when File.Exists(original)
                                    => FilePath.From(original).ToOption().Map<GrasshopperSource>(static file => new GrasshopperSource.OnDisk(file)),
                                _ => None,
                            })
                            .Strict();
                        return sources.MapM(source => source.Open(target).Try().runFin.As())
                            .Map(static outcomes => outcomes.Choose(static outcome => outcome.ToOption()).Strict());
                    }))
                : IO.pure(Seq<Document>())
            select restored).OnMainThread;
}

public static class RecentDocuments {
    private const char Delimiter = ',';

    // --- [QUERIES]

    public static IO<Seq<RecentFiles.File>> List()
        => IO.lift(static () => toSeq(RecentFiles.GetFiles()).Strict());

    public static IO<Option<RecentDocumentRecord>> GetRelevantDate(FilePath path)
        => IO.lift(() => {
            string target = path.To();
            string lookup = toSeq(RecentFiles.GetFiles())
                .Find(entry => StringComparer.OrdinalIgnoreCase.Equals(entry.Path, target))
                .Map(static entry => entry.Path)
                .IfNone(target);
            RecentFiles.GetRelevantDate(lookup, out DateTime time, out RecentFiles.State state);
            return time == default ? Option<RecentDocumentRecord>.None : Some(new RecentDocumentRecord(lookup, time, state));
        });

    public static IO<Seq<RecentPeriodGroup>> GetFilesByPeriod(TimeProvider time)
        => IO.lift(() => {
            DateTime today = time.GetLocalNow().Date;
            Seq<(RecentPeriod Period, RecentFiles.File File)> existing = toSeq(RecentFiles.GetFiles())
                .Filter(static entry => !string.IsNullOrWhiteSpace(entry.Path) && File.Exists(entry.Path))
                .Map(entry => {
                    int days = (today - entry.Time.Date).Days;
                    RecentPeriod period = days switch {
                        <= 0 => RecentPeriod.Today,
                        1 => RecentPeriod.Yesterday,
                        <= 7 => RecentPeriod.ThisWeek,
                        <= 31 => RecentPeriod.ThisMonth,
                        _ => RecentPeriod.Older,
                    };
                    return (Period: period, File: entry);
                })
                .Strict();
            return Seq(RecentPeriod.Today, RecentPeriod.Yesterday, RecentPeriod.ThisWeek, RecentPeriod.ThisMonth, RecentPeriod.Older)
                .Choose(period => {
                    Seq<RecentFiles.File> group = existing.Filter(item => item.Period == period).Map(static item => item.File).Strict();
                    return group.IsEmpty ? Option<RecentPeriodGroup>.None : Some(new RecentPeriodGroup(period, group));
                })
                .Strict();
        });

    // --- [MUTATIONS]

    public static IO<Unit> Add(FilePath path, RecentFiles.State state = RecentFiles.State.Unchanged)
        => IO.lift(() => {
            string raw = path.To();
            return Fault.Unless(
                    !raw.Contains(Delimiter, StringComparison.Ordinal)
                    && !raw.Contains('\r', StringComparison.Ordinal)
                    && !raw.Contains('\n', StringComparison.Ordinal),
                    RhinoReason.Invalid,
                    path)
                .Map(_ => fun(() => { RecentFiles.AddFile(raw, state); })());
        });

    public static IO<int> Purge(FilePath path)
        => IO.lift(() => {
            string target = path.To();
            Seq<string> matches = toSeq(RecentFiles.GetFiles())
                .Filter(entry => StringComparer.OrdinalIgnoreCase.Equals(entry.Path, target))
                .Map(static entry => entry.Path)
                .Distinct(StringComparer.Ordinal)
                .Strict();
            _ = matches.Iter(static stored => { RecentFiles.PurgeFile(stored); });
            return matches.Count;
        });
}
