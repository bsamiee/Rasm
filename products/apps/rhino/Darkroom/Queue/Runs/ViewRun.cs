using Darkroom.Queue.Frames;
using Darkroom.Queue.Planning;
using NodaTime;
using Rasm.RhinoCommon.Render.Queues;
using Rasm.Storage.Files;

namespace Darkroom.Queue.Runs;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ViewJob(QueuedJob Job, ViewWork Work, HashMap<int, KeptGeneration> Frames) {
    internal QueuedRender Entry => Work.Entry;

    internal Seq<SequenceNumber> Completed => Job.Progress.Map(static held => held.Completed).IfNone([]);

    internal Option<string> Failure => Job.Progress.Bind(static held => held.Failure);

    internal Option<string> LeftOut => Job.State is JobState.Failed failed ? Some(failed.Reason) : None;

    internal bool Active => Job.State is JobState.Rendering or JobState.Waiting { For: JobWait.Person };

    internal bool Delivering => Active && Job.Saved >= Job.Frames;

    internal bool Deferred => Job.State is JobState.Waiting && !Active && Failure.IsSome;

    internal bool Unfinished => Job.State is JobState.Failed or JobState.Cancelled;

    internal Option<Instant> EndedAt
        => Job.State switch {
            JobState.Finished finished => Some(finished.At),
            JobState.Failed failed => Some(failed.At),
            JobState.Cancelled cancelled => Some(cancelled.At),
            JobState.Rendering or JobState.Waiting => None,
        };

    internal Option<Instant> FinishedAt => Job.State is JobState.Finished finished ? Some(finished.At) : None;

    internal HashMap<int, KeptGeneration> Committed
        => toHashMap(Completed.Choose(number => Frames.Find(number.To()).Map(frame => (number.To(), frame))));

    // --- [TIMES]

    internal Option<NodaTime.Duration> Measured => Some(Job.Spent).Filter(static spent => spent > NodaTime.Duration.Zero);

    internal Option<NodaTime.Duration> Time
        => Job.Left.Map(left => Job.Spent + left) || Measured.Map(spent => Job.Saved >= Job.Frames ? spent : spent / Job.Saved * Job.Frames);
}

internal sealed record ViewRun(Guid Id, Seq<ViewJob> Jobs) {
    internal Seq<QueuedRender> Entries => Jobs.Map(static job => job.Entry);

    internal bool Ended => Jobs.ForAll(static job => job.Job.Ended);

    internal bool Finished => Ended && !Jobs.Exists(static job => job.Job.State is JobState.Cancelled);

    internal Option<ViewJob> Active => Jobs.Find(static job => job.Active);

    internal Option<Instant> Started => Jobs.Choose(static job => job.Job.Progress.Map(static held => held.Started)).Fold(Option<Instant>.None, static (first, at) => Some(first.Map(held => Instant.Min(held, at)).IfNone(at)));

    internal Option<Instant> EndedAt => Ended ? Last(Jobs.Choose(static job => job.EndedAt)) : None;

    internal Option<Instant> Finishes
        => Jobs.Filter(static job => !job.Job.Ended).Traverse(static job => job.Job.Finishes).As().Bind(Last);

    internal Option<ViewJob> Find(Guid entry) => Jobs.Find(job => job.Entry.Id == entry);

    private static Option<Instant> Last(Seq<Instant> times) => times.Fold(Option<Instant>.None, static (last, at) => Some(last.Map(held => Instant.Max(held, at)).IfNone(at)));

    internal static Seq<ViewRun> Of(QueueReading reading, RenderProgram<ViewWork, ViewFrames> program)
        => toSeq(reading.Jobs.Choose(job => program.Read(job).ToOption().Map(held => new ViewJob(job, held.Work, held.Kept.Map(static kept => kept.Frames).IfNone([]))))
            .OrderBy(static job => job.Job.Id).GroupBy(static job => job.Work.Run).OrderBy(static run => run.Key)
            .Select(static run => new ViewRun(run.Key, toSeq(run.GroupBy(static job => job.Entry.Id).Select(static tries => tries.Last())).Strict()))).Strict();
}
