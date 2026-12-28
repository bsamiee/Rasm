using System.ComponentModel;
using System.Text.Json;
using System.Text.Json.Serialization;
using NodaTime;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;
using Rhino;

namespace Rasm.RhinoCommon.Render.Queues;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record JobState {
    public sealed record Waiting(Seq<Guid> Ahead) : JobState {
        public Option<Instant> Until { get; init; }
        [Description("Why the last try ended, or why nobody here can read the job")] public Option<string> Reason { get; init; }
        [Description("Whether a program known here renders the job")] public bool Served { get; init; } = true;
    }

    public sealed record Rendering(WorkerId By) : JobState {
        public Option<QueuedFrame> Frame { get; init; }
        public Option<RhinoDoc> Document { get; init; }
        public Option<RenderSession> Session { get; init; }
        [Description("Whether a person paused the job")] public bool Paused { get; init; }
        [Description("When another machine can take the job, once this one stopped answering")] public Option<Instant> Silent { get; init; }
    }

    public sealed record Finished(Instant At) : JobState;
    public sealed record Failed(Instant At, string Reason) : JobState;
    public sealed record Cancelled(Instant At) : JobState;
}

public sealed record QueuedFrame(SequenceNumber Number, WorkerId By, Instant Since) {
    public NodaTime.Duration Setup { get; init; }
    public NodaTime.Duration Render { get; init; }
    public NodaTime.Duration Save { get; init; }
    public Seq<FileReceipt> Files { get; init; }

    public NodaTime.Duration Spent => Setup + Render + Save;
}

internal sealed record JobProgress(Instant Started, Seq<QueuedFrame> Rendered = default) {
    public Option<QueuedFrame> Frame { get; init; }
    public Option<OutputAddress> Destination { get; init; }
    public Option<OutputVersion> Version { get; init; }
    public Option<StagedFrame> Pending { get; init; }
    public Option<EncodedBytes> Kept { get; init; }
    public Option<string> Failure { get; init; }
    public int Attempt { get; init; }
    public bool Paused { get; init; }

    internal JobProgress Saved(SequenceNumber number, WorkerId by, int attempt, Func<QueuedFrame, QueuedFrame> made)
        => this with { Rendered = Rendered.Add(made(Frame.Filter(frame => frame.Number == number).IfNone(() => new QueuedFrame(number, by, Started)))), Frame = None, Pending = None, Attempt = attempt };
}

public sealed record QueuedJob(string Program, int Version, string Title, int Frames, EncodedBytes Work) {
    public double Weight { get; init; } = 1d;
    public Guid Submission { get; init; }
    public Option<FilePath> Source { get; init; }
    public Option<WorkerId> Author { get; init; }
    [JsonInclude] internal uint Document { get; init; }
    [JsonInclude] internal int Together { get; init; }

    [JsonIgnore] public Option<string> Key { get; init; }
    [JsonIgnore] public int Priority { get; init; }
    [JsonIgnore] public NodaTime.Duration Delay { get; init; }

    // --- [READING]

    [JsonIgnore] public Guid Id { get; init; }
    [JsonIgnore] public JobState State { get; init; } = new JobState.Waiting([]);
    [JsonIgnore] public Option<RhinoDoc> Origin { get; init; }
    [JsonIgnore] public Option<Instant> Started { get; init; }
    [JsonIgnore] public Seq<QueuedFrame> Rendered { get; init; }
    [JsonIgnore] public Option<OutputAddress> Destination { get; init; }
    [JsonIgnore] public Option<OutputVersion> OutputVersion { get; init; }
    [JsonIgnore] public Option<string> Failure { get; init; }
    [JsonIgnore] public Option<Instant> Starts { get; init; }
    [JsonIgnore] public Option<Instant> Finishes { get; init; }
    [JsonIgnore] public Option<NodaTime.Duration> Left { get; init; }
    internal Option<EncodedBytes> Kept { get; init; }

    public bool Ended => State is JobState.Finished or JobState.Failed or JobState.Cancelled;

    public int Saved => Rendered.Count;

    public NodaTime.Duration Spent => Rendered.Fold(NodaTime.Duration.Zero, static (total, frame) => total + frame.Spent);

    internal QueuedJob At(JobProgress progress)
        => this with {
            Started = Some(progress.Started),
            Rendered = progress.Rendered,
            Destination = progress.Destination,
            OutputVersion = progress.Version,
            Failure = progress.Failure,
            Kept = progress.Kept,
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class QueueForecast {
    private sealed record Plan(Seq<Option<Instant>> Machines, Seq<(QueuedJob Job, Instant Due)> Left, Seq<Guid> Ahead, HashMap<Guid, QueuedJob> Placed);

    internal static Seq<QueuedJob> Of(Seq<WorkItem<JsonElement, JsonElement>> items, Instant now, HashSet<string> served) {
        HashSet<string> known = served.AddOrUpdateRange(items.Filter(item => Held(item, now)).Map(static item => item.Partition));
        Seq<QueuedJob> read = items.Map(item => Read(item, now, known)).Strict();
        HashMap<string, double> rates = toHashMap(toSeq(read.GroupBy(static job => job.Program, StringComparer.Ordinal)).Choose(static program => Rate(toSeq(program)).Map(rate => (program.Key, rate))));
        Option<double> usual = Rate(read);
        Seq<QueuedJob> jobs = read.Map(job => job.Ended ? job : (Rate([job]) || rates.Find(job.Program) || usual).Map(rate => Timed(job, NodaTime.Duration.FromSeconds(rate * job.Weight), now)).IfNone(job)).Strict();
        Seq<QueuedJob> running = jobs.Filter(static job => job.State is JobState.Rendering).Strict();
        Seq<(QueuedJob Job, Instant Due)> waiting = jobs.Zip(items).Filter(static row => row.First.State is JobState.Waiting { Served: true }).Map(static row => (row.First, row.Second.VisibleAt)).Strict();
        Plan plan = waiting.Fold(new Plan(running.IsEmpty ? [Some(now)] : running.Map(static job => job.Finishes), waiting, running.Map(static job => job.Id), []), (state, _) => Placed(state, now));
        return jobs.Map(job => plan.Placed.Find(job.Id).IfNone(job)).Strict();
    }

    private static bool Held(WorkItem<JsonElement, JsonElement> item, Instant now) => item.Status is WorkStatus.Leased && item.VisibleAt > now;

    private static QueuedJob Read(WorkItem<JsonElement, JsonElement> item, Instant now, HashSet<string> known) {
        Fin<(QueuedJob Job, Option<JobProgress> Progress)> read = RenderQueue.Decoded(item.Id, item.Data, item.Checkpoint);
        Option<JobProgress> progress = read.ToOption().Bind(static held => held.Progress);
        QueuedJob job = read.Match(Succ: static held => held.Job,
            Fail: _ => new QueuedJob(item.Partition, 0, item.Partition, 0, new EncodedBytes(CodecKind.Json, default)) { Id = item.Id.To() });
        return job with {
            Priority = item.Priority,
            State = item.Status switch {
                WorkStatus.Completed => new JobState.Finished(item.UpdatedAt),
                WorkStatus.Cancelled => new JobState.Cancelled(item.UpdatedAt),
                WorkStatus.DeadLettered => new JobState.Failed(item.UpdatedAt, item.Detail.IfNone("")),
                WorkStatus.Leased or WorkStatus.Ready => item.Owner.Filter(_ => Held(item, now)).Match<JobState>(
                    Some: owner => new JobState.Rendering(owner) {
                        Frame = progress.Bind(static held => held.Frame),
                        Paused = progress.Exists(static held => held.Paused),
                        Silent = Conversions.Present(item.HeartbeatAt.Exists(beat => now - beat > (item.VisibleAt - beat) / 2), item.VisibleAt),
                    },
                    None: () => new JobState.Waiting([]) {
                        Until = Conversions.Present(item.VisibleAt > now, item.VisibleAt),
                        Reason = read.Match(Succ: _ => item.Detail, Fail: static error => Some(error.Message)),
                        Served = read.IsSucc && known.Contains(item.Partition),
                    }),
            },
        };
    }

    private static Option<double> Rate(Seq<QueuedJob> jobs) {
        (double Seconds, double Weight) measured = jobs.Bind(static job => job.Rendered.Map(frame => (Seconds: frame.Spent.TotalSeconds, job.Weight))).Filter(static row => row.Seconds > 0d)
            .Fold((Seconds: 0d, Weight: 0d), static (sum, row) => (sum.Seconds + row.Seconds, sum.Weight + row.Weight));
        return measured.Weight > 0d ? Some(measured.Seconds / measured.Weight) : None;
    }

    private static QueuedJob Timed(QueuedJob job, NodaTime.Duration each, Instant now) {
        Option<JobState.Rendering> drawn = Optional(job.State as JobState.Rendering);
        NodaTime.Duration under = drawn.Bind(static state => state.Frame).Map(frame => now - frame.Since).IfNone(NodaTime.Duration.Zero);
        NodaTime.Duration left = job.Saved < job.Frames
            ? each * (job.Frames - job.Saved) - NodaTime.Duration.Max(NodaTime.Duration.Zero, NodaTime.Duration.Min(each, under)) : NodaTime.Duration.Zero;
        return job with { Left = Some(left), Finishes = drawn.Filter(static state => !state.Paused).Map(state => state.Silent.IfNone(now) + left) };
    }

    private static Plan Placed(Plan plan, Instant now) {
        (int machine, Option<Instant> free) = plan.Machines.Map(static (at, index) => (Index: index, At: at))
            .Fold((Index: 0, At: Option<Instant>.None), static (best, row) => row.At.Exists(at => best.At.ForAll(held => at < held)) ? row : best);
        Seq<(QueuedJob Job, Instant Due)> ready = plan.Left.Filter(row => row.Due <= free.IfNone(now)).Strict();
        (QueuedJob job, Instant due) = ready.IsEmpty
            ? plan.Left.OrderBy(static row => row.Due).ThenByDescending(static row => row.Job.Priority).ThenBy(static row => row.Job.Id).First()
            : ready.OrderByDescending(static row => row.Job.Priority).ThenBy(static row => row.Due).ThenBy(static row => row.Job.Id).First();
        Option<Instant> starts = free.Map(at => Instant.Max(at, due));
        QueuedJob placed = job with {
            State = job.State is JobState.Waiting waiting ? waiting with { Ahead = plan.Ahead } : job.State,
            Starts = starts,
            Finishes = from at in starts from left in job.Left select at + left,
        };
        return new Plan(plan.Machines.Map((at, index) => index == machine ? placed.Finishes : at).Strict(), plan.Left.Filter(row => row.Job.Id != placed.Id).Strict(),
            plan.Ahead.Add(placed.Id), plan.Placed.Add(placed.Id, placed));
    }
}
