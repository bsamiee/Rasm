using System.ComponentModel;
using System.Globalization;
using Darkroom.Looks;
using Darkroom.Output.Delivery;
using Darkroom.Output.Formats;
using NodaTime;
using Rasm.Editing.Fields;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Queues;
using Rasm.RhinoCommon.UI;
using Rasm.Storage.Files;

namespace Darkroom.Queue;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record RunReading(Option<ViewRun> Work, Seq<RenderFinding> Findings, Seq<Guid> Planned) {
    private sealed record CheckIndex(HashMap<Guid, Seq<RenderFinding>> Refusals, HashMap<string, Seq<Guid>> Affected, Seq<RenderFinding> MissingAssets);

    private readonly (Seq<RenderFinding> Findings, Seq<Guid> Planned, CheckIndex Index) _checks = (Findings, Planned, Indexed(Findings, Planned));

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

    public bool Paused => CurrentRender.Exists(static state => state.Status is RenderStatus.Paused) || Active.Exists(static job => job.Job.State is JobState.Rendering { Paused: true });

    internal bool InProgress => Running || Paused;

    internal bool Waiting => !InProgress && Work.Exists(static run => !run.Ended);

    public bool CanPause => CurrentRender.Exists(static state => state.CanPause);

    public bool CanResume => !Running && Work.Exists(run => run.Ended ? !run.Finished : !Working);

    public bool Delivering => Active.Exists(static job => job.Delivering);

    public Option<Guid> Rendering => Active.Map(static job => job.Entry.Id);

    public Option<SequenceNumber> Position => Active.Bind(static job => job.Job.State is JobState.Rendering { Frame: var frame } ? frame : None).Map(static frame => frame.Number);

    public Seq<QueuedRender> Entries => Work.Map(static run => run.Entries).IfNone([]);

    internal Option<double> Share => Work.Map(static run => (Saved: run.Jobs.Sum(static job => (long)job.Job.Saved), Total: run.Jobs.Sum(static job => (long)job.Job.Frames)))
        .Filter(static count => count.Total > 0L).Map(static count => (double)count.Saved / count.Total);

    private Option<ViewJob> Active => Work.Bind(static run => run.Active);

    // --- [VIEWS]

    internal Option<ViewJob> JobOf(Guid entry) => Work.Bind(run => run.Find(entry));

    public Option<string> Skipped(Guid entry) => JobOf(entry).Bind(static job => job.LeftOut);

    public bool CanRetry(Guid entry) => JobOf(entry).Exists(job => job.Unfinished || (job.Job.State is JobState.Finished && !HasKept(entry)));

    [Description("The views to render again: those that failed or were cancelled, and those whose pictures are gone")]
    internal Seq<QueuedRender> Failed => Entries.Filter(entry => CanRetry(entry.Id)).Strict();

    public bool CanMove(Guid entry) => JobOf(entry).Exists(static job => !job.Job.Ended && !job.Active);

    public bool CanCancel(Guid entry) => JobOf(entry).Exists(static job => !job.Job.Ended);

    public Option<Progress> Of(Guid entry)
        => JobOf(entry).Map(static job => job.LeftOut.Match<Progress>(
            Some: static reason => new Progress.Failed(Error.New(reason)),
            None: () => (job.Active, job.Job.Saved >= job.Job.Frames) switch {
                (true, _) => new Progress.Running(Some((Done: (long)job.Job.Saved, Total: (long)job.Job.Frames))),
                (_, true) => new Progress.Done(),
                (_, false) => new Progress.Waiting(),
            }));

    [Description("How long a view takes, by the last time it rendered with these settings. Its grade makes no difference")]
    public Option<NodaTime.Duration> Time(QueuedRender entry)
        => JobOf(entry.Id).Filter(job => job.Renders(entry with { Look = job.Entry.Look, Grade = job.Entry.Grade })).Bind(static job => job.Time);

    public Option<string> Wait(Guid entry, DateTimeZone zone, CultureInfo culture) {
        string Clock(Instant at) => Wording.FormatClock(at, zone, culture);
        return JobOf(entry).Bind(job => job.Job.State switch {
            JobState.Waiting { Served: false } => Some(Wording.Write(culture, "Run.Program", ("name", job.Job.Program), ("version", job.Job.Version))),
            JobState.Waiting { Until.IsSome: true, Until: var until, Reason: var reason } => until.Map(at => reason.Match(
                Some: failure => Wording.Write(culture, "Run.Retries", ("clock", Clock(at)), ("reason", failure)),
                None: () => Wording.Write(culture, "Run.Starts", ("clock", Clock(at)), ("priority", job.Job.Priority)))),
            JobState.Waiting { Ahead.Count: var ahead } => Some(job.Job.Failure.Map(reason => Wording.Write(culture, "Run.RetryAfter", ("reason", reason)))
                .IfNone(() => ahead is 0 ? Wording.Write(culture, "Run.First") : Wording.Write(culture, "Run.Behind", ("count", ahead)))),
            JobState.Rendering { By: var worker, Silent: var silent, Paused: var paused } =>
                silent.Map(until => Wording.Write(culture, "Run.Silent", ("machine", worker.Host), ("clock", Clock(until))))
                    || Conversions.Present(paused, Wording.Write(culture, "Run.Paused")),
            JobState.Finished or JobState.Failed or JobState.Cancelled => None,
        });
    }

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

    public Fin<EffectChain> Grade(QueuedRender entry, LookLibrary looks, EffectChain stack)
        => JobOf(entry.Id).Bind(static job => job.Work.Grade).Match(Some: ViewWork.Decoded, None: () => entry.Stack(looks, stack));

    internal HashMap<FileIdentity, (FolderPath Folder, Option<OutputTarget> Output, FileReceipt Receipt)> Published
        => toHashMap(from run in Work.ToSeq()
                     from job in run.Jobs
                     from destination in job.Job.Destination.ToSeq()
                     from shot in job.Job.Rendered
                     from kept in job.Frames.Find(shot.Number.To()).ToSeq()
                     let targets = job.Work.Output.Targets
                     from file in targets.Zip(shot.Files).Map(row => (File: (FileIdentity)new FileIdentity.Print(kept, row.First.Recipe), Output: Some(row.First), Receipt: row.Second))
                         + shot.Files.Skip(targets.Count).Choose(receipt => job.Work.Output.Beside
                             .Find(export => export.Extension.Exists(extension => receipt.Key.EndsWith(extension.To(), StringComparison.OrdinalIgnoreCase)))
                             .Map(export => (File: (FileIdentity)new FileIdentity.Companion(export, Some(kept), None), Output: Option<OutputTarget>.None, Receipt: receipt)))
                     select (file.File, (destination.Folder, file.Output, file.Receipt)));

    // --- [CHECKS]

    public HashMap<Guid, Seq<RenderFinding>> Refusals => Checks.Refusals;

    public HashMap<string, Seq<Guid>> Affected => Checks.Affected;

    public Seq<RenderFinding> MissingAssets => Checks.MissingAssets;

    public Option<string> Missing(Guid entry) => Refusals.Find(entry).Bind(static rows => rows.Head).Map(static found => found.Reason.Message);

    public Option<(long MissingFrames, long MissingBytes)> SpaceShortage {
        get {
            long frames = PlannedFrames > 0 ? PlannedFrames : Planned.Count;
            return Findings.Bind(finding => finding.Reason.FoldM(leaf => leaf is Fault<RhinoReason> {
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

    private static CheckIndex Indexed(Seq<RenderFinding> findings, Seq<Guid> planned) {
        Seq<(Guid Entry, RenderFinding Finding)> rows = findings
            .Bind(finding => finding.Jobs.Choose(index => planned.At(index)).Map(entry => (entry, finding))).Strict();
        return new CheckIndex(
            toHashMap(rows.Filter(static row => row.Finding.Refuses)
                .GroupBy(static row => row.Entry, static row => row.Finding).Select(static group => (group.Key, toSeq(group).Strict()))),
            toHashMap(rows.Choose(static row => row.Finding.Asset.Map(asset => (Asset: asset, row.Entry)))
                .GroupBy(static row => row.Asset, static row => row.Entry, StringComparer.Ordinal)
                .Select(static group => (group.Key, toSeq(group).Distinct().Strict()))),
            toSeq(findings.Filter(static finding => finding.Asset.IsSome && finding.Refuses)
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
            run.Match(Some: static held => held.Jobs.Choose(static job => job.Job.State is JobState.Waiting { Until: var until, Reason.IsNone: true } ? until : None).Head, None: () => scheduled),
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
