using Grasshopper2.Doc;
using Rasm.RhinoCommon.Documents;
using Rasm.Storage.Files;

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

public static class RecentDocuments {
    public static IO<Seq<(RecentPeriod Period, Seq<RecentFiles.File> Files)>> ByPeriod(TimeProvider time)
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

    public static IO<Unit> Add(FilePath path, RecentFiles.State state = RecentFiles.State.Unchanged)
        => IO.lift(() => Fault.Unless(path.To().AsSpan().IndexOfAny(',', '\r', '\n') < 0, RhinoReason.Invalid, path))
            .Bind(_ => IO.lift(() => RecentFiles.AddFile(path.To(), state)));

    public static IO<int> Remove(FilePath path)
        => IO.lift(() => RecentFiles.GetFiles().Count(entry => StringComparer.OrdinalIgnoreCase.Equals(entry.Path, path.To()) && RecentFiles.PurgeFile(entry.Path)));
}
