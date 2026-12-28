using System.Text.Json;
using NodaTime;
using Rasm.Storage.Records;

namespace Rasm.RhinoCommon.Render.Queues;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record QueueReading(Seq<QueuedJob> Jobs) {
    private sealed record Row(WorkItem<JsonElement, JsonElement> Item, QueuedJob Job) {
        internal bool Paused => Job.Progress.Exists(static held => held.Paused);

        internal Instant Due(Instant now) => Item.Status is WorkStatus.Leased ? now : Item.VisibleAt;

        internal bool Held(Instant now) => Item.Status is WorkStatus.Leased && Item.VisibleAt > now;

        internal bool Quiet(Instant now) => Item.HeartbeatAt.Exists(beat => now - beat > (Item.VisibleAt - beat) / 2);
    }

    private sealed record Plan(Seq<Option<Instant>> Machines, Seq<Row> Left, Seq<Guid> Ahead, HashMap<Guid, (Seq<Guid> Ahead, Option<Instant> Starts, Option<Instant> Finishes)> Times);

    public Seq<(Guid Id, string Written, Error Reason)> Unreadable { get; init; }

    public Seq<QueuedJob> Submitted(Guid submission) => Jobs.Filter(job => job.Submission == submission);

    public Option<QueuedJob> Find(Guid id) => Jobs.Find(job => job.Id == id);

    // --- [READING]

    internal static QueueReading Of(Seq<WorkItem<JsonElement, JsonElement>> items, Instant now, HashSet<string> served) {
        Seq<(WorkItem<JsonElement, JsonElement> Item, Fin<QueuedJob> Read)> read = items.Map(static item => (Item: item, Read: RenderQueue.Decoded(item.Id, item.Data, item.Checkpoint))).Strict();
        Seq<Row> rows = read.Choose(static held => held.Read.ToOption().Map(job => new Row(held.Item, job with { Priority = held.Item.Priority, State = Ending(held.Item) }))).Strict();
        HashMap<string, double> rates = toHashMap(toSeq(rows.GroupBy(static row => row.Job.Program, StringComparer.Ordinal))
            .Choose(static program => Rate(toSeq(program).Map(static row => row.Job)).Map(rate => (program.Key, rate))));
        Option<double> usual = Rate(rows.Map(static row => row.Job));
        HashMap<Guid, NodaTime.Duration> left = toHashMap(rows.Choose(row =>
            (Rate([row.Job]) || rates.Find(row.Job.Program) || usual).Map(rate => (row.Job.Id, Remaining(row.Job, rate, now)))));
        Seq<Row> leased = rows.Filter(row => row.Held(now)).Strict();
        HashSet<string> known = served.AddOrUpdateRange(leased.Map(static row => row.Item.Partition));
        Seq<Row> waiting = rows.Filter(row => !row.Job.Ended && !row.Held(now) && known.Contains(row.Item.Partition)).Strict();
        Seq<(Guid Id, Option<Instant> Finishes)> running = leased.Map(row => (row.Job.Id, Finishes: row.Paused ? None
            : left.Find(row.Job.Id).Map(span => (row.Quiet(now) ? row.Item.VisibleAt : now) + span))).Strict();
        Plan opening = new(running.IsEmpty ? [Some(now)] : running.Map(static row => row.Finishes), waiting, running.Map(static row => row.Id),
            toHashMap(running.Map(static row => (row.Id, (Seq<Guid>(), Option<Instant>.None, row.Finishes)))));
        Plan plan = waiting.Fold(opening, (state, _) => Placed(state, now, left));
        return new QueueReading(rows.Map(row => {
            (Seq<Guid> ahead, Option<Instant> starts, Option<Instant> finishes) = plan.Times.Find(row.Job.Id).IfNone((Seq<Guid>(), Option<Instant>.None, Option<Instant>.None));
            return row.Job.Ended ? row.Job : row.Job with { State = Current(row, now, known, ahead), Starts = starts, Finishes = finishes, Left = left.Find(row.Job.Id) };
        }).Strict()) {
            Unreadable = read.Choose(static row => row.Read.Match(Succ: static _ => Option<(Guid, string, Error)>.None,
                Fail: error => Some((row.Item.Id.To(), row.Item.Partition, error)))).Strict(),
        };
    }

    private static JobState Ending(WorkItem<JsonElement, JsonElement> item)
        => item.Status switch {
            WorkStatus.Completed => new JobState.Finished(item.UpdatedAt),
            WorkStatus.Cancelled => new JobState.Cancelled(item.UpdatedAt),
            WorkStatus.DeadLettered => new JobState.Failed(item.UpdatedAt, item.Detail.IfNone("")),
            WorkStatus.Ready or WorkStatus.Leased => new JobState.Waiting(new JobWait.Turn([])),
        };

    private static JobState Current(Row row, Instant now, HashSet<string> known, Seq<WorkId> ahead)
        => row.Item.Owner.Filter(_ => row.Held(now)).Match<JobState>(
            Some: owner => (row.Paused, row.Quiet(now)) switch {
                (_, true) => new JobState.Waiting(new JobWait.Machine(owner.Host, row.Item.VisibleAt)),
                (true, false) => new JobState.Waiting(new JobWait.Person()),
                (false, false) => new JobState.Rendering(owner) { Frame = row.Job.Progress.Bind(static held => held.Frame) },
            },
            None: () => new JobState.Waiting((known.Contains(row.Item.Partition), row.Due(now) > now) switch {
                (false, _) => new JobWait.Program(row.Job.Program, row.Job.Version),
                (true, true) => row.Item.Detail.Match<JobWait>(
                    Some: reason => new JobWait.Retry(row.Item.VisibleAt, reason), None: () => new JobWait.Start(row.Item.VisibleAt)),
                (true, false) => new JobWait.Turn(ahead),
            }));

    // --- [FORECAST]

    private static NodaTime.Duration Remaining(QueuedJob job, double rate, Instant now) {
        NodaTime.Duration each = NodaTime.Duration.FromSeconds(rate * job.Weight);
        NodaTime.Duration elapsed = job.Progress.Bind(static held => held.Frame).Map(frame => now - frame.Since).IfNone(NodaTime.Duration.Zero);
        return job.Saved < job.Frames
            ? each * (job.Frames - job.Saved) - NodaTime.Duration.Max(NodaTime.Duration.Zero, NodaTime.Duration.Min(each, elapsed)) : NodaTime.Duration.Zero;
    }

    private static Option<double> Rate(Seq<QueuedJob> jobs) {
        (double Seconds, double Weight) measured = jobs.Fold((Seconds: 0d, Weight: 0d), static (sum, job) => job.Times.Fold(sum, (held, time) => (held.Seconds + time.TotalSeconds, held.Weight + job.Weight)));
        return measured.Weight > 0d ? Some(measured.Seconds / measured.Weight) : None;
    }

    private static Plan Placed(Plan plan, Instant now, HashMap<Guid, NodaTime.Duration> left) {
        (int machine, Option<Instant> free) = plan.Machines.Map(static (at, index) => (Index: index, At: at))
            .Fold((Index: 0, At: Option<Instant>.None), static (best, row) => row.At.Exists(at => best.At.ForAll(held => at < held)) ? row : best);
        Instant moment = free.IfNone(now);
        Seq<Row> due = plan.Left.Filter(row => row.Due(now) <= moment);
        Row next = due.IsEmpty
            ? plan.Left.OrderBy(row => row.Due(now)).ThenByDescending(static row => row.Item.Priority).ThenBy(static row => row.Job.Id).First()
            : due.OrderByDescending(static row => row.Item.Priority).ThenBy(row => row.Due(now)).ThenBy(static row => row.Job.Id).First();
        Option<Instant> starts = free.Map(at => Instant.Max(at, next.Due(now)));
        Option<Instant> finishes = from at in starts from span in left.Find(next.Job.Id) select at + span;
        return new Plan(
            plan.Machines.Map((at, index) => index == machine ? finishes : at).Strict(),
            plan.Left.Filter(row => row.Job.Id != next.Job.Id).Strict(),
            plan.Ahead.Add(next.Job.Id),
            plan.Times.Add(next.Job.Id, (plan.Ahead, starts, finishes)));
    }
}
