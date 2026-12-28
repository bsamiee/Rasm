using System.Globalization;
using Darkroom.Looks;
using Darkroom.Output.Delivery;
using Darkroom.Output.Formats;
using Darkroom.Queue.Frames;
using Darkroom.Queue.Planning;
using NodaTime;
using Rasm.Editing.Fields;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Queues;
using Rasm.RhinoCommon.UI;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;

namespace Darkroom.Queue.Runs;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record RunReading(Option<ViewRun> Work, RenderFindings Findings, Seq<Guid> Planned) {
    private sealed record CheckIndex(HashMap<Guid, Seq<RenderFinding>> Refusals, HashMap<string, Seq<Guid>> Affected, Seq<RenderFinding> MissingAssets);

    private readonly (RenderFindings Findings, Seq<Guid> Planned, CheckIndex Index) _checks = (Findings, Planned, Indexed(Findings, Planned));

    public QueueSettings Settings { get; init; } = new();
    public bool Working { get; init; }
    public bool CanControlRenderer { get; init; }
    public Option<RenderSessionState> CurrentRender { get; init; }
    public Option<OtherRun> Other { get; init; }
    internal HashMap<Guid, KeptGeneration> Kept { get; init; }
    internal HashMap<Guid, KeptGeneration> RunPrints { get; init; }
    internal HashMap<Guid, HashMap<int, KeptGeneration>> Chosen { get; init; }
    internal long PlannedFrames { get; init; }
    internal long PlannedBytes { get; init; }

    // --- [RUN]

    public bool Running => Work.Exists(run => run.Active.IsSome || (Working && !run.Ended && run.Started.IsSome));

    public bool Paused => CurrentRender.Exists(static state => state.Status is RenderStatus.Paused) || Active.Exists(static job => job.Job.State is JobState.Waiting);

    internal bool InProgress => Running || Paused;

    internal bool Waiting => !InProgress && Work.Exists(static run => !run.Ended);

    public bool CanPause => CurrentRender.Exists(static state => state.CanPause);

    public bool CanResume => !Running && Work.Exists(run => run.Ended ? !run.Finished : !Working);

    public bool Delivering => Active.Exists(static job => job.Delivering);

    public Option<Guid> Rendering => Active.Map(static job => job.Entry.Id);

    public Option<SequenceNumber> Position => Active.Bind(static job => job.Job.Progress).Bind(static held => held.Frame).Map(static frame => frame.Number);

    public Seq<QueuedRender> Entries => Work.Map(static run => run.Entries).IfNone([]);

    internal Option<double> Share => Work.Map(static run => (Saved: run.Jobs.Sum(static job => (long)job.Job.Saved), Total: run.Jobs.Sum(static job => (long)job.Job.Frames)))
        .Filter(static count => count.Total > 0L).Map(static count => (double)count.Saved / count.Total);

    private Option<ViewJob> Active => Work.Bind(static run => run.Active);

    // --- [VIEWS]

    internal Option<ViewJob> JobOf(Guid entry) => Work.Bind(run => run.Find(entry));

    internal Option<JobProgress> ProgressOf(Guid entry) => JobOf(entry).Bind(static job => job.Job.Progress);

    public Option<string> Skipped(Guid entry) => JobOf(entry).Bind(static job => job.LeftOut);

    public bool CanRetry(Guid entry) => JobOf(entry).Exists(job => job.Unfinished || (job.Job.State is JobState.Finished && !HasKept(entry)));

    public bool CanMove(Guid entry) => JobOf(entry).Exists(static job => job.Job.State is JobState.Waiting && !job.Active);

    public bool CanCancel(Guid entry) => JobOf(entry).Exists(static job => !job.Job.Ended);

    public Option<Progress> Of(Guid entry)
        => JobOf(entry).Map(static job => job.LeftOut.Match<Progress>(
            Some: static reason => new Progress.Failed(Error.New(reason)),
            None: () => (job.Active, job.Job.Saved >= job.Job.Frames) switch {
                (true, _) => new Progress.Running(Some((Done: (long)job.Job.Saved, Total: (long)job.Job.Frames))),
                (_, true) => new Progress.Done(),
                (_, false) => new Progress.Waiting(),
            }));

    public Option<NodaTime.Duration> Time(QueuedRender entry)
        => JobOf(entry.Id).Filter(job => (job.Entry.RenderIdentity() with { Name = entry.Name, Active = entry.Active }) == entry.RenderIdentity()).Bind(static job => job.Time);

    public Option<string> Wait(Guid entry, DateTimeZone zone, CultureInfo culture)
        => JobOf(entry).Bind(job => job.Job.State is JobState.Waiting { For: var reason } ? Some(reason switch {
            JobWait.Turn when job.Deferred => Wording.Write(culture, "Run.RetryAfter", ("reason", job.Failure.IfNone(""))),
            JobWait.Turn { Ahead.IsEmpty: true } => Wording.Write(culture, "Run.First"),
            JobWait.Turn { Ahead.Count: var ahead } => Wording.Write(culture, "Run.Behind", ("count", ahead)),
            JobWait.Start { At: var at } => Wording.Write(culture, "Run.Starts", ("clock", Wording.FormatClock(at, zone, culture)), ("priority", job.Job.Priority)),
            JobWait.Retry { At: var at, Reason: var failure } => Wording.Write(culture, "Run.Retries", ("clock", Wording.FormatClock(at, zone, culture)), ("reason", failure)),
            JobWait.Machine { Host: var host, Until: var until } => Wording.Write(culture, "Run.Silent", ("machine", host), ("clock", Wording.FormatClock(until, zone, culture))),
            JobWait.Program { Name: var name, Version: var version } => Wording.Write(culture, "Run.Program", ("name", name), ("version", version)),
            JobWait.Person => Wording.Write(culture, "Run.Paused"),
        }) : None);

    public Option<string> Summary(DateTimeZone zone, CultureInfo culture)
        => Work.Filter(_ => Waiting).Bind(run => Conversions.Present(CanResume, Wording.Write(culture, "Run.Unattended"))
            || run.Jobs.Find(static job => !job.Job.Ended).Bind(job => Wait(job.Entry.Id, zone, culture)));

    // --- [PICTURES]

    internal HashMap<Guid, KeptGeneration> AvailablePrints => Work.IsSome ? RunPrints : Kept;

    public bool HasKept(Guid entry) => AvailablePrints.ContainsKey(entry);

    public HashMap<Guid, HashMap<int, KeptGeneration>> Committed
        => toHashMap(Work.ToSeq().Bind(static run => run.Jobs).Map(job => (job.Entry.Id,
            Chosen.Find(job.Entry.Id).IfNone([]).Fold(job.Committed, static (frames, chosen) => frames.ContainsKey(chosen.Key) ? frames.SetItem(chosen.Key, chosen.Value) : frames))));

    public Option<KeptGeneration> Generation(Guid entry, int moment) => Committed.Find(entry).Bind(frames => frames.Find(moment));

    public HashMap<Guid, EncodedBytes> Grades => toHashMap(Work.ToSeq().Bind(static run => run.Jobs).Map(static job => (job.Entry.Id, job.Work.Grade)));

    public Fin<EffectChain> Grade(QueuedRender entry, LookLibrary looks, EffectChain stack)
        => JobOf(entry.Id).Match(Some: static job => ViewWork.Decoded(job.Work.Grade), None: () => entry.Stack(looks, stack));

    internal HashMap<FileIdentity, (FolderPath Folder, OutputTarget Output, FileReceipt Receipt)> Published
        => toHashMap(from run in Work.ToSeq()
                     from job in run.Jobs
                     from progress in job.Job.Progress.ToSeq()
                     from destination in progress.Destination.ToSeq()
                     from shot in progress.Receipts
                     from kept in job.Frames.Find(shot.Number.IfNone(SequenceNumber.MinValue).To()).ToSeq()
                     from pair in job.Work.Output.Targets.Zip(shot.Files)
                     select ((FileIdentity)new FileIdentity.Print(kept, pair.First.Recipe), (destination.Folder, pair.First, pair.Second)));

    // --- [CHECKS]

    public HashMap<Guid, Seq<RenderFinding>> Refusals => Checks.Refusals;

    public HashMap<string, Seq<Guid>> Affected => Checks.Affected;

    public Seq<RenderFinding> MissingAssets => Checks.MissingAssets;

    public Option<string> Missing(Guid entry) => Refusals.Find(entry).Bind(static rows => rows.Head).Map(static found => found.Reason.Message);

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

    private CheckIndex Checks => _checks.Findings == Findings && _checks.Planned == Planned ? _checks.Index : Indexed(Findings, Planned);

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

    // --- [TIMELINE]

    internal RunTimeline Timeline(Seq<QueuedRender> entries, Instant now, TimelinePhase phase, Option<Instant> scheduled = default,
        HashSet<Guid> omitted = default) {
        Option<ViewRun> run = Work.Filter(_ => phase is not TimelinePhase.Plan);
        Seq<RunTimeline.Row> rows = entries.Map(entry => {
            Option<ViewJob> job = run.Bind(held => held.Find(entry.Id));
            int saved = job.Map(static held => held.Job.Saved).IfNone(0);
            Option<string> reason = job.Bind(static held => held.LeftOut) || Missing(entry.Id);
            int work = !entry.Active || omitted.Contains(entry.Id) ? 0 : reason.IsSome ? saved : entry.Frames;
            RunTimeline.TakeState state = (entry.Active, omitted.Contains(entry.Id), reason.IsSome, job.Exists(static held => held.Active), job.Exists(static held => held.Deferred)) switch {
                (false, _, _, _, _) => new RunTimeline.TakeState.Off(),
                (_, true, _, _, _) or (_, _, true, _, _) => new RunTimeline.TakeState.LeftOut(reason, job.Filter(static held => held.LeftOut.IsSome).Bind(static held => held.EndedAt)),
                (_, _, _, true, _) => new RunTimeline.TakeState.Rendering(),
                (_, _, _, _, true) => new RunTimeline.TakeState.Deferred(),
                _ when job.IsSome && saved >= entry.Frames => new RunTimeline.TakeState.Saved(job.Bind(static held => held.EndedAt)),
                _ => new RunTimeline.TakeState.Waiting(),
            };
            return new RunTimeline.Row(entry, work, job.IsSome ? saved : entry.Frames, state, JobOf(entry.Id).Bind(static held => held.Measured), Time(entry));
        }).Strict();
        Seq<RunTimeline.Row> included = rows.Filter(static row => row.Work > 0).Strict();
        Option<NodaTime.Duration> duration = included.IsEmpty ? None
            : included.Traverse(static row => row.Omitted ? row.Measured : row.Duration).As().Map(static times => times.Fold(NodaTime.Duration.Zero, static (total, time) => total + time));
        Option<Instant> completed = phase is TimelinePhase.Finished ? run.Bind(static held => held.EndedAt) : None;
        Option<Instant> forecast = phase is TimelinePhase.Run ? run.Bind(static held => held.Finishes) : None;
        return new RunTimeline(rows, duration, now, run.Bind(static held => held.Started),
            run.Match(Some: static held => held.Jobs.Choose(static job => job.Job.State is JobState.Waiting { For: JobWait.Start { At: var at } } ? Some(at) : None).Head, None: () => scheduled),
            completed, completed || forecast || run.Match(Some: static _ => None, None: () => from start in scheduled from total in duration select start + total),
            forecast.Map(at => NodaTime.Duration.Max(NodaTime.Duration.Zero, at - now)),
            toHashMap(run.ToSeq().Bind(static held => held.Jobs).Map(static job => (job.Entry.Id, (job.Job.Starts, job.Job.Finishes)))));
    }
}

internal sealed record OtherRun(Option<uint> DocumentSerial, string Name, string View, Option<QueuedRender> Entry, long Saved, long Total, Option<Instant> Finish);

internal enum TimelinePhase { Plan, Run, Finished }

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

    internal sealed record Row(QueuedRender Entry, int Work, int Saved, TakeState State, Option<NodaTime.Duration> Measured, Option<NodaTime.Duration> Duration) {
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
