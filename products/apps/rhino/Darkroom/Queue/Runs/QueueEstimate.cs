using System.Globalization;
using Darkroom.Queue.Planning;
using NodaTime;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;

namespace Darkroom.Queue.Runs;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record QueueEstimate(long Completed, long Total, Option<(NodaTime.Duration Remaining, Instant Finish)> Prediction) {
    private HashMap<Guid, NodaTime.Duration> Times { get; init; }
    private HashMap<Guid, NodaTime.Duration> Measured { get; init; }
    private HashMap<Guid, NodaTime.Duration> Remaining { get; init; }

    public Option<NodaTime.Duration> Time(Guid entry) => Times.Find(entry);

    internal Option<NodaTime.Duration> Observed(Guid entry) => Measured.Find(entry);

    public Option<NodaTime.Duration> Left(Guid entry) => Remaining.Find(entry);

    public static QueueEstimate Of(QueueJob job, QueueProgress progress, Instant now, Option<int> sampled = default) {
        int sampleSize = sampled.IfNone(1);
        Seq<(Guid Id, Option<RenderQuality> Quality, (int Count, NodaTime.Duration Total, NodaTime.Duration Sample) Samples, int Count, int Done)> rows = job.Entries.Map(entry => {
            Option<TakeProgress> take = progress.Take(entry.Id);
            Seq<Option<FrameTiming>> frames = take.Map(static held => held.Frames).IfNone([]);
            (int Count, NodaTime.Duration Total, NodaTime.Duration Sample) samples = frames.Somes().Select(static timing => timing.Setup + timing.Render + timing.Save)
                .Where(static time => time > NodaTime.Duration.Zero)
                .Aggregate((Count: 0, Total: NodaTime.Duration.Zero, Sample: NodaTime.Duration.Zero), (held, time) =>
                    (held.Count + 1, held.Total + time, held.Count < sampleSize ? time : held.Sample));
            return (entry.Id, entry.Quality, Samples: samples,
                Count: take.Exists(static held => held.SkippedAt.IsSome) ? frames.Count : entry.Frames, Done: frames.Count);
        }).Strict();
        Option<NodaTime.Duration> mean = Mean(rows.Map(static row => row.Samples));
        Seq<(Guid Id, int Count, int Done, NodaTime.Duration Measured, Option<NodaTime.Duration> Rate)> timed = rows.Map(row => (row.Id, row.Count, row.Done,
            Measured: row.Samples.Total,
            Rate: (sampled.IsSome ? Conversions.Present(row.Samples.Count > 0, row.Samples.Sample)
                : Mean([row.Samples])) || Mean(rows.Filter(other => other.Quality == row.Quality).Map(static other => other.Samples)) || mean)).Strict();
        Seq<(Guid Id, int Count, int Done, NodaTime.Duration Measured, Option<NodaTime.Duration> Rate)> pending = timed.Filter(static row => row.Count > row.Done).Strict();
        HashMap<Guid, NodaTime.Duration> remaining = toHashMap(pending.Choose(row => from each in row.Rate
                                                                                     let elapsed = progress.FrameStarted.Filter(_ => progress.Rendering == Some(row.Id)).Map(at => now - at).IfNone(NodaTime.Duration.Zero)
                                                                                     where elapsed < each
                                                                                     select (row.Id, each * (row.Count - row.Done) - NodaTime.Duration.Max(NodaTime.Duration.Zero, elapsed))));
        Option<NodaTime.Duration> span = Conversions.Present(!pending.IsEmpty && remaining.Count == pending.Count,
            remaining.Values.Aggregate(NodaTime.Duration.Zero, static (total, each) => total + each));
        return new QueueEstimate(progress.Batch.Completed, job.Entries.Sum(static entry => (long)entry.Frames), span.Map(left => (left, now + left))) {
            Times = toHashMap(timed.Choose(row => row.Count == row.Done
                ? Conversions.Present(row.Measured > NodaTime.Duration.Zero, (row.Id, row.Measured))
                : row.Rate.Map(each => (row.Id, each * (row.Count - row.Done) + row.Measured)))),
            Remaining = remaining,
            Measured = toHashMap(timed.Choose(static row =>
                Conversions.Present(row.Measured > NodaTime.Duration.Zero, (row.Id, row.Measured)))),
        };
    }

    public string Description(DateTimeZone zone, CultureInfo culture)
        => Prediction.Match(
            Some: prediction => DarkroomWords.Write(culture, "Night.Ready",
                ("span", DarkroomWords.FormatSpan(prediction.Remaining, culture)),
                ("clock", DarkroomWords.FormatClock(prediction.Finish, zone, culture))),
            None: () => DarkroomWords.Write(culture, "Morning.Headline", ("done", Completed), ("total", Total)));

    private static Option<NodaTime.Duration> Mean(Seq<(int Count, NodaTime.Duration Total, NodaTime.Duration Sample)> samples)
        => samples.Sum(static held => (long)held.Count) switch {
            > 0L and var count => Some(samples.Fold(NodaTime.Duration.Zero, static (total, held) => total + held.Total) / count),
            _ => None,
        };
}
