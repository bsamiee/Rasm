using System.ComponentModel.DataAnnotations;
using System.Diagnostics;
using System.Globalization;
using NodaTime;
using NodaTime.TimeZones;
using Rasm.Data;
using Rasm.Data.Files;
using Rasm.Data.Records;
using Rasm.Data.Sqlite;
using Rasm.Hosting;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.UI;
using Rasm.Telemetry;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rhino;

namespace Darkroom.Queue;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record QueueHeartbeat(NodaTime.Duration Interval, [property: Range(1, 1000)] int Misses) {
    public NodaTime.Duration Silence => Interval * Misses;
}

internal sealed record QueueSettings : IDomains<QueueSettings> {
    public static Seq<DomainRule<QueueSettings>> Domains { get; } = [
        DomainRule.Of((QueueSettings settings) => settings.After, static _ => Seq<MachinePower>(new MachinePower.Sleep(), new MachinePower.ShutDown(TimeSpan.FromSeconds(60)))),
    ];

    [Range(0, int.MaxValue)] public int Retries { get; init; } = 3;
    public NodaTime.Duration Delay { get; init; } = NodaTime.Duration.FromSeconds(1);
    public QueueHeartbeat Heartbeat { get; init; } = new(NodaTime.Duration.FromSeconds(3), 10);
    public bool SampleEstimate { get; init; } = true;
    public bool KeepAwake { get; init; } = true;
    public Option<MachinePower> After { get; init; }
    public NoticeSettings Notices { get; init; } = NoticeSettings.Default;
    public long DiskReserve { get; init; } = 256L << 20;
    [Range(1, int.MaxValue)] public int KeptSide { get; init; } = 1920;
}

internal closed record RunAct {
    internal sealed record Now(QueuedRender Entry) : RunAct;

    internal sealed record Start(QueueTarget Target) : RunAct;

    internal sealed record Again(Guid Entry) : RunAct;

    internal sealed record Resume : RunAct;

    internal sealed record Stop : RunAct;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class QueueRun {

    // --- [STATE]

    private const string Renders = "renders";
    private const string Database = "queue.db";
    private const string JobVariable = "RENDER_JOB";
    private const string ParentVariable = "RENDER_PARENT";
    private const string AwakeReason = "Render queue";

    private static readonly Atom<long> s_beats = Atom(0L);
    private static readonly Ref<Option<ForkIO<Unit>>> s_after = Ref(Option<ForkIO<Unit>>.None);

    private static IO<QueueSettings> Settings => DarkroomSettings.Stored.Read.Map(static settings => settings.Queue);

    private static IO<Instant> Clock => IO.lift(static () => DarkroomPlugIn.Clock.GetUtcNow().ToInstant());

    private static DateTimeZone Zone => BclDateTimeZone.FromTimeZoneInfo(DarkroomPlugIn.Clock.LocalTimeZone);

    // --- [READS]

    public static StateSource<RunReading> Of(RhinoDoc doc)
        => new(
            Reading(doc).Map(static reading => Seq(reading)),
            Source.merge(
                RenderQueue.Of(doc).Changed,
                HostEvent.Of(s_beats).Signal.Source,
                new Source<Unit>(SourceT.foreverM<IO, Unit>(Settings.Bind(static settings => IO.yieldFor(settings.Heartbeat.Interval.ToTimeSpan()))))),
            static _ => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, nameof(RunReading))));

    internal static IO<Seq<WorkItem<QueueJob, QueueProgress>>> Live(QueueSettings settings)
        => Stored(settings, store =>
            from leased in store.Run(WorkQueue.Inspect(Renders, QueueJob.Codec, QueueProgress.Codec, status: Some(WorkStatus.Leased)))
            from stale in store.Run(WorkQueue.Inspect(Renders, QueueJob.Codec, QueueProgress.Codec, status: Some(WorkStatus.Leased), staleAfter: Some(settings.Heartbeat.Silence)))
            select leased.Filter(item => !stale.Exists(held => held.Id == item.Id)));

    internal static IO<Unit> Release(QueueSettings settings, WorkId id, ReleaseAction action)
        => Stored(settings, store => store.Run(WorkQueue.Release(Renders, id, action))).Map(static _ => unit);

    private static IO<RunReading> Reading(RhinoDoc doc)
        => from settings in Settings
           from queue in Queued(doc)
           from job in QueueJob.Of(doc, queue)
           from planned in (
                   from plan in QueuePlan.Of(doc, job, settings)
                   from findings in RenderFindings.Of(plan.Checked, Some(QueueChecks.Of(job, new QueueTarget.Here(), settings)))
                   select (Names: plan.Names.Bind(static row => row.Names), Findings: findings))
               | @catch(static error => error.IsExpected, static error => IO.pure((Names: Seq<OutputName>(), Findings: new RenderFindings([new RenderFinding(CheckGrade.Refusal, error)]))))
           from items in Stored(settings, static store => store.Run(WorkQueue.Inspect(Renders, QueueJob.Codec, QueueProgress.Codec)))
           let work = items.Filter(item => item.Partition == job.Partition).Last || items.Find(static item => item.Status is WorkStatus.Leased)
           from now in Clock
           from alive in work.Traverse(item => Alive(item, settings, now)).As()
           select new RunReading(work, alive.IfNone(false), work.Bind(item => item.Checkpoint.Map(progress => QueueEstimate.Of(item.Data, progress, now, sampled: false))), planned.Findings) {
               Planned = job.Entries.Map(static entry => entry.Id),
               Names = planned.Names,
           };

    private static IO<bool> Alive(WorkItem<QueueJob, QueueProgress> item, QueueSettings settings, Instant now)
        => item.Owner
            .Filter(_ => item.HeartbeatAt.Exists(beat => now - beat < settings.Heartbeat.Silence))
            .Traverse(static owner => owner.IsLocalAlive() | @catch(static error => error.IsType<Fault<DataReason>>(), static _ => IO.pure(false)))
            .As()
            .Map(static alive => alive.IfNone(false));

    // --- [ACTS]

    public static IO<Unit> Act(RhinoDoc doc, RunAct act)
        => act switch {
            RunAct.Start { Target: var target } => Queued(doc).Bind(queue => Started(doc, queue, target)),
            RunAct.Now { Entry: var entry } => Queued(doc).Bind(queue => Started(doc, queue with { Entries = [entry with { Active = true }] }, new QueueTarget.Here())),
            RunAct.Again { Entry: var id } => Queued(doc).Bind(queue => IO.lift(queue.Entries.Find(entry => entry.Id == id).ToFin(Fault.Of(DarkroomReason.Unqueued, id)))
                .Bind(entry => Started(doc, queue with { Entries = [entry with { Active = true }] }, new QueueTarget.Here()))),
            RunAct.Resume => Resumed(doc),
            RunAct.Stop => Stopped,
        };

    private static IO<Unit> Started(RhinoDoc doc, RenderQueue queue, QueueTarget target)
        => from settings in Settings
           from job in QueueJob.Of(doc, queue)
           from plan in QueuePlan.Of(doc, job, settings)
           from findings in RenderFindings.Of(plan.Checked, Some(QueueChecks.Of(job, target, settings)))
           from cautioned in IO.lift(() => Session.Logger.Iter(logger => findings.Found
               .Filter(static found => found.Grade is CheckGrade.Caution)
               .Iter(found => Cautioned(logger, found.Reason.Message))))
           from accepted in IO.lift(findings.Accepted)
           from ran in target switch {
               QueueTarget.Here => IO.lift(() => ignore(Session.Start(Worked(doc, job, settings)))),
               QueueTarget.JobFile { Folder: var folder, Stem: var stem } => job.Packed(doc, folder, stem).Map(static _ => unit),
               QueueTarget.OtherRhino other => HandedOver(doc, job, other, settings),
           }
           select unit;

    private static IO<Unit> HandedOver(RhinoDoc doc, QueueJob job, QueueTarget.OtherRhino other, QueueSettings settings)
        => from saved in when(other.Quits, QueueChecks.Saved).As()
           from packed in job.Packed(doc, other.Folder, other.Stem)
           from queued in Stored(settings, store => store.Run(Enqueued(packed.Job, settings)))
           from keys in IO.lift((Variable(JobVariable), Variable(ParentVariable)).Apply(static (job, parent) => (Job: job, Parent: parent)).As())
           from opened in RhinoProcess.Open(new RhinoStart {
               Script = Some(Macro.Of(QueueCommands.RenderJob)),
               Environment = toHashMap(Seq((keys.Job, packed.File.To()))
                   + Conversions.Present(other.Quits, (keys.Parent, Environment.ProcessId.ToString(CultureInfo.InvariantCulture))).ToSeq()),
           })
           from quit in when(other.Quits, RhinoProcess.Quit.OnMainThread).As()
           select unit;

    private static IO<Unit> Resumed(RhinoDoc doc)
        => from settings in Settings
           from now in Clock
           from items in Stored(settings, static store => store.Run(WorkQueue.Inspect(Renders, QueueJob.Codec, QueueProgress.Codec)))
           from readings in items.MapM(item => Alive(item, settings, now).Map(alive => new RunReading(Some(item), alive, None, new RenderFindings([]))))
           from item in IO.lift(readings.Filter(static reading => reading.Interrupted).Last.Bind(static reading => reading.Work).ToFin(Fault.Of(DarkroomReason.Missing, nameof(RunAct.Resume))))
           from released in (item.Status switch {
               WorkStatus.Cancelled => Some<ReleaseAction>(new ReleaseAction.Requeue(None)),
               WorkStatus.Leased => Some<ReleaseAction>(new ReleaseAction.Reclaim(None)),
               _ => None,
           }).Traverse(action => Release(settings, item.Id, action)).As()
           from started in IO.lift(() => ignore(Session.Start(Belongs(doc, item.Data) switch {
               true => Worked(doc, item.Data, settings),
               false => Opened(item.Data).Use(opened => Worked(opened, item.Data, settings)),
           })))
           select unit;

    private static IO<Unit> Stopped
        => from settings in Settings
           from live in Live(settings)
           from released in live.MapM(item => Release(settings, item.Id, new ReleaseAction.Cancel()))
           from pending in s_after.Exchange(static _ => None)
           from cancelled in pending.Traverse(static fork => fork.Cancel).As()
           select unit;

    // --- [RUNS]

    private static IO<Unit> Worked(RhinoDoc doc, QueueJob job, QueueSettings settings)
        => settings.KeepAwake switch {
            true => MachinePower.Awake(AwakeReason, Leasing(doc, job, settings)),
            false => Leasing(doc, job, settings),
        };

    private static IO<Unit> Leasing(RhinoDoc doc, QueueJob job, QueueSettings settings)
        => Stored(settings, store =>
            from queued in store.Run(Enqueued(job, settings))
            from worker in WorkerId.Current
            from leased in Monad.recur<IO, Unit, Unit>(unit, _ => store
                    .Run(WorkQueue.Lease(Renders, worker, settings.Heartbeat.Silence, QueueJob.Codec, QueueProgress.Codec, Some(job.Partition)))
                    .Bind(found => found.Match(
                        Some: lease => Leased(doc, store, lease, settings).Map(static _ => Next.Loop<Unit, Unit>(unit)),
                        None: static () => IO.pure(Next.Done<Unit, Unit>(unit)))))
                .As()
            select unit);

    private static IO<Unit> Leased(RhinoDoc doc, Rasm.Data.Store store, Lease<QueueJob, QueueProgress> lease, QueueSettings settings)
        => from started in Clock
           from held in atomIO(lease.Resume.IfNone(() => new QueueProgress(started, new BatchProgress([]))))
           from outcome in awaitAny(Ran(doc, store, lease, settings, held), Renewed(store, lease, settings)).Map(static _ => Option<Error>.None)
               | @catch(static _ => true, static error => IO.pure(Some(error)))
           from environment in IO.env
           from ended in outcome.Match(
               None: () => Succeeded(doc, store, lease, settings, held),
               Some: error => (environment.Token.IsCancellationRequested, error.Is(Errors.Cancelled), Fenced(error)) switch {
                   (true, _, _) => IO.fail<Unit>(error),
                   (false, true, _) => Finished(store, lease, new WorkOutcome.Cancel())
                       .Bind(_ => held.ValueIO)
                       .Bind(progress => NoticeSender.Notify(settings.Notices, new QueueNotice.Stopped(progress.Batch.Completed))),
                   (false, false, true) => NoticeSender.Notify(settings.Notices, new QueueNotice.Failed(error)),
                   (false, false, false) => Retried(store, lease, settings, error),
               })
           select ended;

    private static IO<Unit> Ran(RhinoDoc doc, Rasm.Data.Store store, Lease<QueueJob, QueueProgress> lease, QueueSettings settings, Atom<QueueProgress> held)
        => (from plan in QueuePlan.Of(doc, lease.Data, settings)
            let report = Reported(store, lease, held)
            from batch in (lease.Attempt, lease.Resume.IsSome) switch {
                (1, false) => NoticeSender.Notify(settings.Notices, new QueueNotice.Started(plan.Batch.Takes.Count, plan.Batch.Frames)).Bind(_ => settings.SampleEstimate switch {
                    true =>
                        from sampled in plan.Sampled.Run(doc, report)
                        from progress in held.ValueIO
                        from now in Clock
                        from estimated in NoticeSender.Notify(settings.Notices, new QueueNotice.Estimate(QueueEstimate.Of(lease.Data, progress, now, sampled: true)))
                        from rest in plan.Batch.Run(doc, report, Some(sampled))
                        select rest,
                    false => plan.Batch.Run(doc, report),
                }),
                _ => plan.Batch.Run(doc, report, lease.Resume.Map(static progress => progress.Batch)),
            }
            select unit).OnMainThread;

    private static Func<BatchEvent, IO<Unit>> Reported(Rasm.Data.Store store, Lease<QueueJob, QueueProgress> lease, Atom<QueueProgress> held)
        => happened => happened switch {
            BatchEvent.Rendering => IO.pure(unit),
            BatchEvent.Saved { Take: var take, Moment: var moment, Timing: var timing } =>
                from usage in ProcessUsage.Current
                from progress in held.SwapIO(was => was with { Peak = long.Max(was.Peak, usage.Peak) })
                from now in Clock
                from logged in IO.lift(() => Session.Logger.Iter(logger => Rendered(logger, take, moment.Number.Map(static number => number.To()).ToNullable(),
                    timing.Setup, timing.Render, timing.Save, progress.Peak, QueueEstimate.Of(lease.Data, progress, now, sampled: false).Description(Zone))))
                select unit,
            BatchEvent.Progressed { Progress: var batch } =>
                from progress in held.SwapIO(was => was with { Batch = batch })
                from outcome in store.Run(lease.Checkpoint(progress))
                from accepted in IO.lift(Renewal(outcome))
                from beat in s_beats.SwapIO(static count => count + 1)
                select unit,
        };

    private static IO<Unit> Renewed(Rasm.Data.Store store, Lease<QueueJob, QueueProgress> lease, QueueSettings settings)
        => (from waited in IO.yieldFor(settings.Heartbeat.Interval.ToTimeSpan())
            from outcome in store.Run(lease.Renew(settings.Heartbeat.Silence))
            from renewed in IO.lift(Renewal(outcome))
            select unit).Repeat();

    // --- [ENDINGS]

    private static IO<Unit> Succeeded(RhinoDoc doc, Rasm.Data.Store store, Lease<QueueJob, QueueProgress> lease, QueueSettings settings, Atom<QueueProgress> held)
        => from finished in Finished(store, lease, new WorkOutcome.Complete())
           from progress in held.ValueIO
           from now in Clock
           from told in NoticeSender.Notify(
               settings.Notices,
               new QueueNotice.Complete(progress.Batch.Completed, now - progress.Started),
               settings.After.Map(_ => (Caption: LocalText.Of("Cancel").Local, Run: Act(doc, new RunAct.Stop()))))
           from after in settings.After.Traverse(static power => power.Run.Fork().Bind(static fork => s_after.Exchange(_ => Some(fork)))).As()
           select unit;

    private static IO<Unit> Retried(Rasm.Data.Store store, Lease<QueueJob, QueueProgress> lease, QueueSettings settings, Error error)
        => from finished in Finished(store, lease, new WorkOutcome.Retry(settings.Delay, Some(error.Message)))
           from items in store.Run(WorkQueue.Inspect(Renders, QueueJob.Codec, QueueProgress.Codec, id: Some(lease.Id)))
           from told in when(
               items.Exists(static item => item.Status is WorkStatus.DeadLettered),
               NoticeSender.Notify(settings.Notices, new QueueNotice.RetriesExhausted(settings.Retries))).As()
           from waited in IO.yieldFor(settings.Delay.ToTimeSpan())
           select unit;

    private static IO<Unit> Finished(Rasm.Data.Store store, Lease<QueueJob, QueueProgress> lease, WorkOutcome outcome)
        => from finished in store.Run(lease.Finish(outcome))
           from beat in s_beats.SwapIO(static count => count + 1)
           select unit;

    private static Fin<Unit> Renewal(LeaseOutcome outcome)
        => outcome switch {
            LeaseOutcome.Applied => unit,
            LeaseOutcome.Cancelled => Errors.Cancelled,
            _ => Fault.Of(DataReason.Fenced, outcome),
        };

    private static bool Fenced(Error error) => error.Filter<Fault<DataReason>>().Head is Fault<DataReason> fault && fault.Reason.Exists(static reason => reason == DataReason.Fenced);

    // --- [JOBS]

    public static IO<Unit> Offered => IO.lift(static () => ignore(Session.Start(Offering)));

    public static IO<Unit> Job(CommandRun run)
        => from keys in IO.lift((Variable(JobVariable), Variable(ParentVariable)).Apply(static (job, parent) => (Job: job, Parent: parent)).As())
           let keyed = Conversions.Present(Environment.GetEnvironmentVariable(keys.Job))
           from path in keyed.Match(
               Some: static held => IO.lift(FilePath.From(held)),
               None: () => Prompt.Of("Render job file", new ValueRequest<string>(new Domain<string>.File(new FileRules(FileChoice.Open) { Kinds = [(nameof(QueueJob), Seq(".json"))] })))
                   .Ask(run.Document)
                   .Bind(static entered => IO.lift(FilePath.From(entered.Value))))
           from parent in IO.lift(Conversions.Present(Environment.GetEnvironmentVariable(keys.Parent))
               .Traverse(static text => int.TryParse(text, NumberStyles.None, CultureInfo.InvariantCulture, out int id) switch {
                   true => Fin.Succ(id),
                   false => Fin.Fail<int>(Fault.Of(DarkroomReason.ProcessId, text)),
               })
               .As())
           from job in QueueJob.Read(path)
           from settings in Settings
           from link in IO.lift(static () => new TraceLink(ProcessEnvironment.Extract(Session.Activities.Map(static activities => activities.Name).ToOption()), ActivityKind.Consumer))
           from started in IO.lift(() => ignore(Session.Start(
               from exited in parent.Traverse(Exited).As()
               from worked in Opened(job).Use(doc => Worked(doc, job, settings))
               from quit in when(keyed.IsSome, RhinoProcess.Quit.OnMainThread).As()
               select unit,
               nameof(Job),
               Some(link))))
           select unit;

    private static IO<Unit> Offering
        => from settings in Settings
           from worker in WorkerId.Current
           from stale in Stored(settings, store => store.Run(WorkQueue.Inspect(
               Renders, QueueJob.Codec, QueueProgress.Codec, status: Some(WorkStatus.Leased), staleAfter: Some(settings.Heartbeat.Silence))))
           from reclaimed in stale
               .Filter(item => item.Owner.Exists(owner => string.Equals(owner.Host, worker.Host, StringComparison.OrdinalIgnoreCase)))
               .MapM(item => item.Owner.Traverse(static owner => owner.IsLocalAlive()).As()
                   .Bind(alive => when(!alive.IfNone(false), Release(settings, item.Id, new ReleaseAction.Reclaim(None))).As()))
           from items in Stored(settings, static store => store.Run(WorkQueue.Inspect(Renders, QueueJob.Codec, QueueProgress.Codec)))
           from posted in items
               .Filter(static item => item.Status is WorkStatus.Ready or WorkStatus.Cancelled && item.Checkpoint.IsSome)
               .MapM(item => NoticeSender.Notify(
                   settings.Notices with { Topic = None },
                   new QueueNotice.Stopped(item.Checkpoint.Map(static progress => progress.Batch.Completed).IfNone(0L)),
                   Some((Caption: LocalText.Of("Resume").Local, Run: IO.lift(static () => Conversions.Required(RhinoDoc.ActiveDoc)).Bind(static doc => Act(doc, new RunAct.Resume()))))))
           select unit;

    // --- [STORE]

    private static IO<T> Stored<T>(QueueSettings settings, Func<Rasm.Data.Store, IO<T>> body)
        => from path in IO.lift(static () => Session.PlugIn.Bind(static plugIn => FilePath.From(Path.Join(Directory.CreateDirectory(plugIn.SettingsDirectory).FullName, Database))))
           from value in new SqliteAddress(Path: Some(path), BusyTimeout: Some(settings.Heartbeat.Interval / 2)).Use(Clock, body)
           select value;

    private static Op<WriteOutcome<WorkId>> Enqueued(QueueJob job, QueueSettings settings)
        => WorkQueue.Enqueue(Renders, job.Partition, job, QueueJob.Codec, settings.Retries + 1, dedupeKey: Some(job.Partition));

    private static IO<RenderQueue> Queued(RhinoDoc doc) => RenderQueue.Of(doc).Read.Map(static held => held.Head.IfNone(RenderQueue.Empty));

    private static DocumentSource Opened(QueueJob job)
        => job.Model.Match<DocumentSource>(Some: static model => new DocumentSource.Window(model, WindowClose.Close), None: () => new DocumentSource.Keyed(job.Document));

    private static bool Belongs(RhinoDoc doc, QueueJob job)
        => job.Model.Match(
            Some: model => Conversions.Present(doc.Path).Bind(static path => FilePath.From(path).ToOption()).Exists(path => path == model),
            None: () => job.Document == doc.RuntimeSerialNumber);

    private static IO<Unit> Exited(int process)
        => use(() => Process.GetProcessById(process)).Bind(static held => IO.liftAsync(environment => held.WaitForExitAsync(environment.Token).ToUnit())).Bracket()
            | @catch(static error => error.HasException<ArgumentException>(), static _ => IO.pure(unit));

    private static Fin<string> Variable(string name) => Session.Activities.Map(activities => ProcessEnvironment.Key(Some(activities.Name), name));

    // --- [LOGS]

    [LoggerMessage(Level = LogLevel.Warning, Message = "render queue caution: {Caution}")]
    private static partial void Cautioned(ILogger logger, string caution);

    [LoggerMessage(Level = LogLevel.Information,
        Message = "render queue take {Take} frame {Frame}: setup {Setup}, render {Render}, save {Save}, peak footprint {Peak} bytes, {Estimate}")]
    private static partial void Rendered(ILogger logger, int take, int? frame, NodaTime.Duration setup, NodaTime.Duration render, NodaTime.Duration save, long peak, string estimate);
}
