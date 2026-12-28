using Darkroom.Looks;
using Darkroom.Output.Delivery;
using Darkroom.Output.Formats;
using Darkroom.Queue.Frames;
using Darkroom.Queue.Planning;
using NodaTime;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.UI;
using Rasm.Skia.Interfaces;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;

namespace Darkroom.Queue.Runs;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record RunReading(Option<WorkItem<QueueJob, QueueProgress>> Work, bool Alive, Option<QueueEstimate> Estimate, RenderFindings Findings,
    Seq<Guid> Planned) {
    private sealed record CheckIndex(HashMap<Guid, Seq<RenderFinding>> Refusals, HashMap<string, Seq<Guid>> Affected, Seq<RenderFinding> MissingAssets);

    private readonly (Option<WorkItem<QueueJob, QueueProgress>> Work, HashMap<Guid, (QueuedRender Entry, Option<TakeProgress> Take)> Rows) _takes
        = (Work, Indexed(Work));

    private readonly (RenderFindings Findings, Seq<Guid> Planned, CheckIndex Index) _checks = (Findings, Planned, Indexed(Findings, Planned));

    public Option<HashSet<Guid>> Retrying { get; init; }

    internal HashMap<Guid, KeptGeneration> Kept { get; init; }
    internal HashMap<Guid, KeptGeneration> RunPrints { get; init; }
    internal long PlannedFrames { get; init; }
    internal long PlannedBytes { get; init; }

    internal HashMap<Guid, KeptGeneration> AvailablePrints => Work.IsSome ? RunPrints : Kept;

    internal HashMap<FileIdentity, (FolderPath Folder, OutputTarget Output, FileReceipt Receipt)> Published
        => toHashMap(from work in Work.ToSeq()
                     from checkpoint in work.Checkpoint.ToSeq()
                     from take in checkpoint.Batch.Takes
                     from destination in take.Destination.ToSeq()
                     from shot in take.Receipts
                     from frames in checkpoint.Generations.Find(take.Take).ToSeq()
                     from kept in frames.Find(shot.Number.IfNone(SequenceNumber.MinValue).To()).ToSeq()
                     from pair in work.Data.Output.Targets.Zip(shot.Files)
                     select ((FileIdentity)new FileIdentity.Print(kept, pair.First.Recipe), (destination.Folder, pair.First, pair.Second)));

    private Option<QueueProgress> Checkpoint => Work.Bind(static item => item.Checkpoint);
    private Option<QueueProgress> ActiveCheckpoint => Checkpoint.Filter(_ => Running);

    public Option<Guid> Rendering => ActiveCheckpoint.Bind(static held => held.Rendering);
    public Option<SequenceNumber> Position => ActiveCheckpoint.Bind(static held => held.Position);
    public bool Delivering => ActiveCheckpoint.Exists(static progress => progress.DeliveringAt.IsSome);
    public HashMap<string, Seq<Guid>> Affected => Checks.Affected;
    public bool Paused { get; init; }
    public bool CanPause { get; init; }
    public Option<RenderSessionState> CurrentRender { get; init; }
    public bool WaitingForParent { get; init; }
    public Option<OtherRunSummary> OtherDocument { get; init; }
    public Seq<RenderFinding> MissingAssets => Checks.MissingAssets;
    public QueueSettings Settings { get; init; } = new();

    public Option<(long MissingFrames, long MissingBytes)> SpaceShortage {
        get {
            long frames = PlannedFrames > 0 ? PlannedFrames : Planned.Count;
            return Findings.Found.Bind(finding => finding.Reason.FoldM(leaf => leaf is Fault<RhinoReason> {
                Reason: var reason,
                Subject: ValueTuple<FolderPath, long, long>(_, var free, var needed),
            } && reason == Some(RhinoReason.Unwritable) && needed > free
            ? Seq((
                MissingFrames: PlannedBytes > 0 && PlannedFrames > 0
                    ? long.Clamp(long.CreateSaturating(((Int128)(needed - free) * PlannedFrames + PlannedBytes - 1) / PlannedBytes), 1L, PlannedFrames)
                    : long.Max(1L, frames),
                MissingBytes: needed - free))
            : []).As()).Head;
        }
    }

    public bool Running => Work.Exists(static item => item.Status is WorkStatus.Leased) && Alive;

    internal bool InProgress => Running || Paused;

    public bool CanControlRenderer => Running && Work.Bind(static item => item.Owner).Exists(static owner => owner.IsCurrent());

    public bool Interrupted
        => Paused || Work.Exists(item => (item.Status is WorkStatus.Leased && !Alive)
            || (item.Status is WorkStatus.Ready or WorkStatus.Cancelled && item.Checkpoint.IsSome));

    public bool CanResume => !Running && (Interrupted || Work.Exists(static item => item.Status is WorkStatus.DeadLettered));

    public Seq<QueuedRender> Entries => Work.Map(static item => item.Data.Entries).IfNone([]);

    public HashMap<Guid, EncodedBytes> Grades => Work.Map(static item => item.Data.GradesAt(item.Checkpoint)).IfNone([]);

    public Fin<EffectChain> Grade(QueuedRender entry, LookLibrary looks, EffectChain stack)
        => Work.Match(Some: item => item.Data.Grade(entry, looks, stack, item.Checkpoint), None: () => entry.Stack(looks, stack));

    public bool HasKept(Guid entry) => AvailablePrints.ContainsKey(entry);

    public HashMap<Guid, HashMap<int, KeptGeneration>> Committed => Checkpoint.Map(progress => progress.Committed(Entries)).IfNone([]);

    public Option<KeptGeneration> Generation(Guid entry, int moment)
        => TakeOf(entry).Filter(take => take.CompletedPositions.Exists(position => position.To() == moment))
            .Bind(_ => Checkpoint.Bind(progress => progress.Generations.Find(entry)).Bind(frames => frames.Find(moment)));

    public bool CanRetry(Guid entry)
        => Work.Exists(item => item.Status switch {
            WorkStatus.Leased => Skipped(entry).IsSome && Retrying.Exists(requested => !requested.Contains(entry)),
            WorkStatus.Completed => Skipped(entry).IsSome || (TakeOf(entry).Exists(static take => !take.Frames.IsEmpty) && !HasKept(entry)),
            WorkStatus.Cancelled or WorkStatus.DeadLettered => Takes.Find(entry)
                .Exists(held => held.Take.Exists(take => take.Pending.IsNone && take.Frames.Count < held.Entry.Frames)),
            WorkStatus.Ready => false,
        });

    public Option<Progress> Of(Guid entry)
        => Takes.Find(entry).Map(held => held.Take.Match(
            Some: take => take.Skipped.Match<Progress>(
                Some: static reason => new Progress.Failed(Error.New(reason)),
                None: () => take.Frames.Count >= held.Entry.Frames ? new Progress.Done()
                    : Rendering == Some(entry) ? new Progress.Running(Some((Done: (long)take.Frames.Count, Total: (long)held.Entry.Frames)))
                    : new Progress.Waiting()),
            None: () => Rendering == Some(entry) ? new Progress.Running(None) : new Progress.Waiting()));

    public Option<TakeProgress> TakeOf(Guid entry) => Takes.Find(entry).Bind(static held => held.Take);

    public Option<string> Skipped(Guid entry) => TakeOf(entry).Bind(static take => take.Skipped);

    public HashMap<Guid, Seq<RenderFinding>> Refusals => Checks.Refusals;

    public Option<string> Missing(Guid entry) => Refusals.Find(entry).Bind(static rows => rows.Head).Map(static found => found.Reason.Message);

    public Option<NodaTime.Duration> Time(QueuedRender entry) => Takes.Find(entry.Id)
        .Filter(held => (held.Entry.RenderIdentity() with { Name = entry.Name, Active = entry.Active }) == entry.RenderIdentity())
        .Bind(_ => Estimate.Bind(estimate => estimate.Time(entry.Id)));

    public Option<NodaTime.Duration> Left(Guid entry) => Estimate.Bind(estimate => estimate.Left(entry));

    internal RunTimeline Timeline(Seq<QueuedRender> entries, Instant now, TimelinePhase phase, Option<Instant> scheduled = default,
        HashSet<Guid> omitted = default) {
        bool planning = phase is TimelinePhase.Plan;
        Option<Instant> started = planning ? None : Checkpoint.Map(static progress => progress.Started);
        Option<Instant> finished = phase is TimelinePhase.Morning
            ? Work.Filter(static work => work.Status is WorkStatus.Completed).Map(static work => work.UpdatedAt) : None;
        Option<(NodaTime.Duration Remaining, Instant Finish)> forecast = phase is TimelinePhase.Run && CanControlRenderer && !Paused && !Delivering
            ? Estimate.Bind(static estimate => estimate.Prediction) : None;
        TakeFailure failure = Work.Bind(static work => work.Data.Failure).IfNone(Settings.Failure);
        Seq<RunTimeline.Row> rows = entries.Map(entry => {
            Option<TakeProgress> take = TakeOf(entry.Id);
            int saved = take.Map(static held => held.Receipts.Count).IfNone(0);
            bool active = !planning && Rendering == Some(entry.Id);
            bool deferred = !planning && !active && failure is TakeFailure.Last && take.Exists(static held => held.PriorFailure.IsSome);
            Option<string> reason = (!planning ? take.Bind(static held => held.Skipped) : None) || Missing(entry.Id);
            int work = !entry.Active || omitted.Contains(entry.Id) ? 0 : reason.IsSome ? planning ? 0 : saved : entry.Frames;
            Option<NodaTime.Duration> measured = Estimate.Bind(estimate => estimate.Observed(entry.Id));
            RunTimeline.TakeState state = (entry.Active, omitted.Contains(entry.Id), reason.IsSome, active, deferred) switch {
                (false, _, _, _, _) => new RunTimeline.TakeState.Off(),
                (_, true, _, _, _) or (_, _, true, _, _) => new RunTimeline.TakeState.LeftOut(reason, take.Bind(static held => held.SkippedAt)),
                (_, _, _, true, _) => new RunTimeline.TakeState.Rendering(),
                (_, _, _, _, true) => new RunTimeline.TakeState.Deferred(),
                _ when !planning && saved >= entry.Frames => new RunTimeline.TakeState.Saved(take.Bind(static held => held.FinishedAt)),
                _ => new RunTimeline.TakeState.Waiting(),
            };
            return new RunTimeline.Row(entry, work, planning ? entry.Frames : saved, state, measured, Time(entry), planning ? None : Left(entry.Id));
        }).Strict();
        Seq<RunTimeline.Row> included = rows.Filter(static row => row.Work > 0).Strict();
        Option<NodaTime.Duration> duration = included.IsEmpty ? None
            : included.Traverse(static row => row.Omitted ? row.Measured : row.Duration).As().Map(static times => times.Fold(NodaTime.Duration.Zero, static (total, time) => total + time));
        Option<Instant> planFinish = from start in scheduled from total in duration select start + total;
        Option<Instant> finish = finished || forecast.Map(static current => current.Finish) || (planning ? planFinish : None);
        Option<Instant> waiting = planning ? scheduled : Work.Filter(work => work.Status is WorkStatus.Ready && work.VisibleAt > now)
            .Map(static work => work.VisibleAt);
        Seq<RunTimeline.Row> pending = toSeq(included.Where(static row => row.Saved < row.Entry.Frames && !row.Omitted)
            .OrderBy(static row => row.Active ? 0 : row.Deferred ? 2 : 1)).Strict();
        HashMap<Guid, (Option<Instant> Start, Option<Instant> Finish)> due = pending.Fold(
            (End: forecast.Map(_ => now), Rows: HashMap<Guid, (Option<Instant>, Option<Instant>)>()),
            static (held, row) => {
                Option<Instant> end = from at in held.End from remaining in row.Remaining select at + remaining;
                return (end, held.Rows.Add(row.Entry.Id, (held.End, end)));
            }).Rows;
        return new(rows, duration, now, started, waiting, finished, finish, forecast.Map(static current => current.Remaining), due);
    }

    public RenderQueue Passing(RenderQueue queue) {
        HashMap<Guid, Seq<RenderFinding>> refused = Refusals;
        return queue with { Entries = queue.Entries.Map(entry => refused.ContainsKey(entry.Id) ? entry with { Active = false } : entry) };
    }

    public Option<string> Summary(DateTimeZone zone, Instant now)
        => Work.Bind(item => (item.Status, item.Detail) switch {
            (WorkStatus.Ready, _) when WaitingForParent => Some(DarkroomWords.Write(LocalText.Culture, "Run.WaitForExit")),
            (WorkStatus.Ready, { IsSome: true } detail) when item.VisibleAt > now => detail.Map(reason => DarkroomWords.Write(LocalText.Culture, "Run.Retries",
                ("clock", DarkroomWords.FormatClock(item.VisibleAt, zone, LocalText.Culture)), ("reason", reason))),
            (WorkStatus.Ready, _) when item.VisibleAt <= now && OtherDocument.IsSome
                => OtherDocument.Map(other => DarkroomWords.Write(LocalText.Culture, "Run.WaitingFor", ("doc", other.DocumentName))),
            (WorkStatus.Ready, var detail) when item.VisibleAt <= now => detail.Map(reason =>
                DarkroomWords.Write(LocalText.Culture, "Run.RetryAfter", ("reason", reason))) || Some(DarkroomWords.Write(LocalText.Culture, "Run.Queued")),
            (WorkStatus.Ready, _) => Some(DarkroomWords.Write(LocalText.Culture, "Run.Starts",
                ("clock", DarkroomWords.FormatClock(item.VisibleAt, zone, LocalText.Culture)), ("priority", item.Priority))),
            (WorkStatus.DeadLettered, var detail) => Some(DarkroomWords.Write(LocalText.Culture, "Notice.Queue.Exhausted",
                ("retries", item.Attempts), ("reason", detail.IfNone(() => DarkroomWords.Write(LocalText.Culture, "Run.Stop"))))),
            (WorkStatus.Leased or WorkStatus.Completed or WorkStatus.Cancelled, _) => None,
        });

    private CheckIndex Checks => _checks.Findings == Findings && _checks.Planned == Planned ? _checks.Index : Indexed(Findings, Planned);

    private HashMap<Guid, (QueuedRender Entry, Option<TakeProgress> Take)> Takes => _takes.Work == Work ? _takes.Rows : Indexed(Work);

    private static HashMap<Guid, (QueuedRender Entry, Option<TakeProgress> Take)> Indexed(Option<WorkItem<QueueJob, QueueProgress>> work)
        => work.Map(item => {
            HashMap<Guid, TakeProgress> completed = item.Checkpoint.Map(static progress => progress.Batch.ByTake).IfNone([]);
            return toHashMap(item.Data.Entries.Map(entry => (entry.Id, (entry, completed.Find(entry.Id)))));
        }).IfNone([]);

    private static CheckIndex Indexed(RenderFindings findings, Seq<Guid> planned) {
        Seq<(Guid Entry, RenderFinding Finding)> rows = findings.Found
            .Choose(finding => finding.Job.Bind(index => planned.At(index)).Map(entry => (entry, finding))).Strict();
        return new CheckIndex(
            toHashMap(rows.Filter(static row => row.Finding.Grade is CheckGrade.Refusal)
                .GroupBy(static row => row.Entry, static row => row.Finding).Select(static group => (group.Key, toSeq(group).Strict()))),
            toHashMap(rows.Choose(static row => row.Finding.Asset.Map(asset => (Asset: asset, row.Entry)))
                .GroupBy(static row => row.Asset, static row => row.Entry, StringComparer.Ordinal)
                .Select(static group => (group.Key, toSeq(group).Distinct().Strict()))),
            toSeq(findings.Found.Filter(static finding => finding.Asset.IsSome && finding.Grade is CheckGrade.Refusal)
                .DistinctBy(static finding => finding.Asset)).Strict());
    }
}

internal sealed record OtherRunSummary(Option<uint> DocumentSerial, string DocumentName, QueuedRender ActiveView, long Completed, long Total, Option<Instant> Finish);

internal enum TimelinePhase { Plan, Run, Morning }

internal sealed record RunTimeline(Seq<RunTimeline.Row> Rows, Option<NodaTime.Duration> Duration, Instant Now,
    Option<Instant> Started, Option<Instant> Scheduled, Option<Instant> CompletedAt, Option<Instant> Finish,
    Option<NodaTime.Duration> Remaining, HashMap<Guid, (Option<Instant> Start, Option<Instant> Finish)> Due) {
    internal closed record TakeState {
        internal sealed record Off : TakeState;
        internal sealed record LeftOut(Option<string> Reason, Option<Instant> At) : TakeState;
        internal sealed record Waiting : TakeState;
        internal sealed record Deferred : TakeState;
        internal sealed record Rendering : TakeState;
        internal sealed record Saved(Option<Instant> At) : TakeState;
    }

    internal sealed record Row(QueuedRender Entry, int Work, int Saved, TakeState State,
        Option<NodaTime.Duration> Measured, Option<NodaTime.Duration> Duration, Option<NodaTime.Duration> Remaining) {
        public float Share => (float)Saved / int.Max(1, Entry.Frames);
        public bool Active => State is TakeState.Rendering;
        public bool Deferred => State is TakeState.Deferred;
        public bool Omitted => State is TakeState.LeftOut or TakeState.Off;
        public Option<string> Omission => State is TakeState.LeftOut omitted ? omitted.Reason : None;
    }

    internal float OmissionShare { get; init; } = 0.07f;
    internal float OmissionLimit { get; init; } = 0.25f;

    internal float Span(Row row) => row.Omitted || row.Work <= 0 ? 0f : Duration.IsSome
        ? row.Duration.Map(static duration => (float)duration.TotalSeconds).IfNone(0f) : row.Work;

    internal HashMap<Guid, float> Weights {
        get {
            Seq<(Guid Id, float Weight)> widths = Rows.Map(row => (row.Entry.Id, Weight: Span(row))).Strict();
            Seq<float> measured = widths.Map(static row => row.Weight).Filter(static span => span is > 0f and < float.PositiveInfinity).Strict();
            float total = measured.Fold(0f, static (sum, value) => sum + value);
            int omitted = int.Max(1, widths.Count - measured.Count);
            float slot = measured.IsEmpty ? 1f : float.Max(float.Epsilon,
                float.Min(OmissionShare * total / measured.Count, OmissionLimit * total / omitted));
            return toHashMap(widths.Map(row => (row.Id, row.Weight is > 0f and < float.PositiveInfinity ? row.Weight : slot)));
        }
    }

    public float Weight(Row row) => Weights.Find(row.Entry.Id).IfNone(1f);

    public Option<Instant> Opens => Started || Scheduled;
}
