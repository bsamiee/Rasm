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
using Darkroom.Looks;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.UI;
using Rasm.Telemetry;
using Rasm.Traversals;
using Rasm.UI.Editing.Properties;
using Rhino;

namespace Darkroom.Queue;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record QueueHeartbeat(NodaTime.Duration Interval, [property: Range(1, 1000)] int Misses) {
    public NodaTime.Duration Silence => Interval * Misses;
}

internal sealed record QueueSettings : IDomains<QueueSettings> {
    public static Seq<DomainRule<QueueSettings>> Domains { get; } = [
        DomainRule.Of(static (QueueSettings settings) => settings.After, static _ => Seq<MachinePower>(new MachinePower.Sleep(), new MachinePower.ShutDown(NodaTime.Duration.FromMinutes(1)))),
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
    public TakeFailure Failure { get; init; } = new TakeFailure.Last();
}

internal closed record RunAct {
    internal sealed record Now(QueuedRender Entry) : RunAct;

    internal sealed record Start(QueueTarget Target) : RunAct;

    internal sealed record Resume : RunAct;

    internal sealed record Stop : RunAct;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class QueueRun {

    // --- [STATE]

    private const string Renders = "renders";
    private const string JobVariable = "RENDER_JOB";
    private const string ParentVariable = "RENDER_PARENT";

    private static readonly Atom<long> s_beats = Atom(0L);
    private static readonly Ref<Option<ForkIO<Unit>>> s_after = Ref(Option<ForkIO<Unit>>.None);

    private static IO<QueueSettings> Settings => DarkroomSettings.Stored.Read.Map(static settings => settings.Queue);

    private static IO<Instant> Clock => IO.lift(static () => DarkroomPlugIn.Clock.GetCurrentInstant());

    internal static DateTimeZone Zone => BclDateTimeZone.FromTimeZoneInfo(DarkroomPlugIn.Clock.LocalTimeZone);

    // --- [READS]

    public static ReadModel<RunReading> Reading { get; } = new(RenderQueue.Marks, Read) {
        AllDocuments = HostEvent.Of(s_beats).Signal
            + HostEvent.Of(new Source<Unit>(SourceT.foreverM<IO, Unit>(Settings.Bind(static settings => IO.yieldFor(settings.Heartbeat.Interval.ToTimeSpan()))))),
    };

    internal static IO<Seq<WorkItem<QueueJob, QueueProgress>>> Live(QueueSettings settings)
        => Stored(settings, store =>
            from leased in store.Run(Work.Inspect(Renders, QueueJob.Codec, QueueProgress.Codec, Some(new WorkFilter(Status: Some(WorkStatus.Leased)))))
            from stale in store.Run(Work.Inspect(Renders, QueueJob.Codec, QueueProgress.Codec, Some(new WorkFilter(Status: Some(WorkStatus.Leased), StaleAfter: Some(settings.Heartbeat.Silence)))))
            select leased.Filter(item => !stale.Exists(held => held.Id == item.Id)));

    internal static IO<Unit> Release(QueueSettings settings, WorkId id, ReleaseAction action)
        => Stored(settings, store => store.Run(Work.Release(Renders, id, action))).Map(static _ => unit);

    private static IO<RunReading> Read(RhinoDoc doc)
        => from settings in Settings
           from queue in RenderQueue.Read(doc)
           from job in QueueJob.Of(doc, queue)
           from partition in IO.lift(job.Partition)
           from planned in (
                   from plan in QueuePlan.Of(doc, job, settings)
                   from findings in RenderFindings.Of(plan.Checked, Some(QueueChecks.Of(job, new QueueTarget.Here(), settings)))
                   select (Names: plan.Names.Bind(static row => row.Names), Findings: findings))
               | @catch(static error => error.IsExpected, static error => IO.pure((Names: Seq<OutputName>(), Findings: new RenderFindings([new RenderFinding(CheckGrade.Refusal, error)]))))
           from items in Stored(settings, static store => store.Run(Work.Inspect(Renders, QueueJob.Codec, QueueProgress.Codec)))
           let work = items.Filter(item => string.Equals(item.Partition, partition, StringComparison.Ordinal)).Last || items.Find(static item => item.Status is WorkStatus.Leased)
           from now in Clock
           from alive in work.Traverse(item => Alive(item, settings, now)).As()
           from kept in KeptFrames.Held(queue.Entries.Map(static entry => entry.Id))
           select new RunReading(work, alive.IfNone(noneValue: false), work.Bind(item => item.Checkpoint.Map(progress => QueueEstimate.Of(item.Data, progress, now, sampled: false))), planned.Findings) {
               Planned = job.Entries.Map(static entry => entry.Id),
               Names = planned.Names,
               Kept = kept,
           };

    private static IO<bool> Alive(WorkItem<QueueJob, QueueProgress> item, QueueSettings settings, Instant now)
        => item.Owner
            .Filter(_ => item.HeartbeatAt.Exists(beat => now - beat < settings.Heartbeat.Silence))
            .Traverse(static owner => owner.IsLocalAlive() | @catch(static error => error.IsType<Fault<DataReason>>(), static _ => IO.pure(value: false)))
            .As()
            .Map(static alive => alive.IfNone(noneValue: false));

    // --- [ACTS]

    public static IO<Unit> Act(RhinoDoc doc, RunAct act)
        => act switch {
            RunAct.Start { Target: var target } => RenderQueue.Read(doc).Bind(queue => Started(doc, queue, target)),
            RunAct.Now { Entry: var entry } => Previewed(doc, entry),
            RunAct.Resume => Resumed(doc),
            RunAct.Stop =>
                from settings in Settings
                from live in Live(settings)
                from waiting in Stored(settings, static store => store.Run(Work.Inspect(Renders, QueueJob.Codec, QueueProgress.Codec, Some(new WorkFilter(Status: Some(WorkStatus.Ready))))))
                from released in (live + waiting).MapM(item => Release(settings, item.Id, new ReleaseAction.Cancel()))
                from cancelled in After(None)
                select unit,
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
               QueueTarget.Here => IO.lift(() => ignore(Session.StartAsync(Worked(doc, job, settings)))),
               QueueTarget.JobFile { Folder: var folder, Stem: var stem } => job.Packed(doc, folder, stem).Map(static _ => unit),
               QueueTarget.OtherRhino other => HandedOver(doc, job, other, settings),
           }
           select unit;

    private static IO<Unit> Previewed(RhinoDoc doc, QueuedRender entry)
        => from settings in Settings
           from queue in RenderQueue.Read(doc)
           let job = entry.Job with { Closes = false }
           from findings in RenderFindings.Of(new RenderPlan(doc, [job], []), Some(RenderCheck.Standard(settings.DiskReserve)))
           from accepted in IO.lift(findings.Accepted)
           from started in IO.lift(() => ignore(Session.StartAsync(job
               .Run(doc, session => when(queue.Entries.Exists(held => held.Id == entry.Id), Kept(doc, entry, session, settings)).As())
               .OnMainThread)))
           select unit;

    private static IO<Unit> Kept(RhinoDoc doc, QueuedRender entry, RenderSession session, QueueSettings settings)
        => (from stack in EffectList.State<DarkroomEffect, EffectChain>(doc)
            from run in DarkroomEffect.Definition.Run(Some(doc), stack)
            from camera in new CameraSource.Rendered(Some(entry.View)).Read(doc)
            from graded in use(GradedFrame.Open(run, session, camera))
            from kept in KeptFrames.Keep(entry.Id, 0, graded, settings.KeptSide)
            select kept).Bracket();

    private static IO<Unit> HandedOver(RhinoDoc doc, QueueJob job, QueueTarget.OtherRhino other, QueueSettings settings)
        => from saved in when(other.Quits, QueueChecks.Saved).As()
           from packed in job.Packed(doc, other.Folder, other.Stem)
           from partition in IO.lift(packed.Job.Partition)
           from now in Clock
           from queued in Stored(settings, store => store.Run(Enqueued(packed.Job, partition, settings, now)))
           from keys in IO.lift((Variable(JobVariable), Variable(ParentVariable)).Apply(static (job, parent) => (Job: job, Parent: parent)).As())
           from opened in RhinoProcess.Open(new RhinoStart {
               Hidden = true,
               Script = Some(Macro.Of(QueueCommands.RenderJob)),
               Environment = toHashMap(Seq((Key: keys.Job, Value: packed.File.To()))
                   + Conversions.Present(other.Quits, (Key: keys.Parent, Value: Environment.ProcessId.ToString(CultureInfo.InvariantCulture))).ToSeq()),
           })
           from quit in when(other.Quits, RhinoProcess.Quit.OnMainThread).As()
           select unit;

    private static IO<Unit> Resumed(RhinoDoc doc)
        => from settings in Settings
           from now in Clock
           from items in Stored(settings, static store => store.Run(Work.Inspect(Renders, QueueJob.Codec, QueueProgress.Codec)))
           from readings in items.MapM(item => Alive(item, settings, now).Map(alive => new RunReading(Some(item), alive, None, new RenderFindings([]))))
           from item in IO.lift(readings.Filter(static reading => reading.Interrupted).Last.Bind(static reading => reading.Work).ToFin(Fault.Of(DarkroomReason.Missing, nameof(RunAct.Resume))))
           from released in (item.Status switch {
               WorkStatus.Cancelled => Some<ReleaseAction>(new ReleaseAction.Requeue(None)),
               WorkStatus.Leased => Some<ReleaseAction>(new ReleaseAction.Reclaim(None)),
               _ => None,
           }).Traverse(action => Release(settings, item.Id, action)).As()
           from started in IO.lift(() => ignore(Session.StartAsync(Belongs(doc, item.Data) switch {
               true => Worked(doc, item.Data, settings),
               false => Opened(item.Data).Use(opened => Worked(opened, item.Data, settings)),
           })))
           select unit;

    // --- [RUNS]

    private static IO<Unit> Worked(RhinoDoc doc, QueueJob job, QueueSettings settings)
        => settings.KeepAwake switch {
            true => MachinePower.Awake("Render queue", Leasing(doc, job, settings)),
            false => Leasing(doc, job, settings),
        };

    private static IO<Unit> Leasing(RhinoDoc doc, QueueJob job, QueueSettings settings)
        => Stored(settings, store =>
            from partition in IO.lift(job.Partition)
            from now in Clock
            from queued in store.Run(Enqueued(job, partition, settings, now))
            from worker in WorkerId.Current
            from leased in Monad.recur<IO, Unit, Unit>(unit, _ => store
                    .Run(Work.Lease(Renders, worker, settings.Heartbeat.Silence, QueueJob.Codec, QueueProgress.Codec, partition: Some(partition)))
                    .Bind(IO<Next<Unit, Unit>> (Seq<Lease<QueueJob, QueueProgress>> found) => found.IsEmpty switch {
                        true => Due(store, partition).Bind(IO<Next<Unit, Unit>> (Option<NodaTime.Duration> due) => due.Match(
                            Some: wait => IO.yieldFor(NodaTime.Duration.Min(wait, settings.Heartbeat.Interval).ToTimeSpan()).Map(static _ => Next.Loop<Unit, Unit>(unit)),
                            None: static () => IO.pure(Next.Done<Unit, Unit>(unit)))),
                        false => found.MapM(lease => Leased(doc, store, lease, settings)).Map(static _ => Next.Loop<Unit, Unit>(unit)),
                    }))
                .As()
            select unit);

    private static IO<Option<NodaTime.Duration>> Due(Store store, string partition)
        => from items in store.Run(Work.Inspect(Renders, QueueJob.Codec, QueueProgress.Codec, Some(new WorkFilter(Status: Some(WorkStatus.Ready)))))
           from now in Clock
           select items
               .Filter(item => string.Equals(item.Partition, partition, StringComparison.Ordinal))
               .Map(static item => item.VisibleAt)
               .Min<Seq, Instant>()
               .Map(visible => NodaTime.Duration.Max(visible - now, NodaTime.Duration.Zero));

    private static IO<Unit> Leased(RhinoDoc doc, Store store, Lease<QueueJob, QueueProgress> lease, QueueSettings settings)
        => from started in Clock
           from held in atomIO(lease.Resume.IfNone(() => new QueueProgress(started, new BatchProgress([]))))
           from outcome in awaitAny(Ran(doc, store, lease, settings, held), Renewed(store, lease, settings)).Map(static _ => Option<Error>.None)
               | @catch(static _ => true, static error => IO.pure(Some(error)))
           from environment in IO.env
           from ended in outcome.Match(
               Some: error => (environment.Token.IsCancellationRequested, error.Is(Errors.Cancelled), DataReason.Fenced.IsCauseOf(error)) switch {
                   (true, _, _) => IO.fail<Unit>(error),
                   (false, true, _) => Finished(store, lease, new WorkOutcome.Cancel())
                       .Bind(_ => held.ValueIO)
                       .Bind(progress => NoticeSender.Notify(settings.Notices, new QueueNotice.Stopped(progress.Batch.Completed))),
                   (false, false, true) => NoticeSender.Notify(settings.Notices, new QueueNotice.Failed(error)),
                   (false, false, false) =>
                       from finished in Finished(store, lease, new WorkOutcome.Retry(settings.Delay, Some(error.Message)))
                       from items in store.Run(Work.Inspect(Renders, QueueJob.Codec, QueueProgress.Codec, Some(new WorkFilter(Id: Some(lease.Id)))))
                       from told in when(
                           items.Exists(static item => item.Status is WorkStatus.DeadLettered),
                           NoticeSender.Notify(settings.Notices, new QueueNotice.RetriesExhausted(settings.Retries, error.Message))).As()
                       select unit,
               },
               None: () => Succeeded(doc, store, lease, settings, held))
           select ended;

    private static IO<Unit> Ran(RhinoDoc doc, Store store, Lease<QueueJob, QueueProgress> lease, QueueSettings settings, Atom<QueueProgress> held)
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

    private static Func<BatchEvent, IO<Unit>> Reported(Store store, Lease<QueueJob, QueueProgress> lease, Atom<QueueProgress> held)
        => happened => happened switch {
            BatchEvent.Rendering or BatchEvent.Deferred => IO.pure(unit),
            BatchEvent.Skipped { Take: var take, Reason: var reason } => IO.lift(() => Session.Logger.Iter(logger => Skipped(logger, take, reason.Message))),
            BatchEvent.Saved { Take: var take, Moment: var moment, Timing: var timing } =>
                from usage in ProcessUsage.Read()
                from progress in held.SwapIO(was => was with { Peak = long.Max(was.Peak, usage.PeakBytes) })
                from now in Clock
                from logged in IO.lift(() => Session.Logger.Filter(static logger => logger.IsEnabled(LogLevel.Information)).Iter(logger => Rendered(logger, take, moment.Number.Map(static number => number.To()).ToNullable(),
                    timing.Setup, timing.Render, timing.Save, progress.Peak, QueueEstimate.Of(lease.Data, progress, now, sampled: false).Description(Zone))))
                select unit,
            BatchEvent.Progressed { Progress: var batch } =>
                from progress in held.SwapIO(was => was with { Batch = batch })
                from outcome in store.Run(lease.Checkpoint(progress))
                from accepted in IO.lift(Renewal(outcome))
                from beat in s_beats.SwapIO(static count => count + 1)
                select unit,
        };

    private static IO<Unit> Renewed(Store store, Lease<QueueJob, QueueProgress> lease, QueueSettings settings)
        => (from waited in IO.yieldFor(settings.Heartbeat.Interval.ToTimeSpan())
            from outcome in store.Run(lease.Renew(settings.Heartbeat.Silence))
            from renewed in IO.lift(Renewal(outcome))
            select unit).Repeat();

    // --- [ENDINGS]

    private static IO<Unit> Succeeded(RhinoDoc doc, Store store, Lease<QueueJob, QueueProgress> lease, QueueSettings settings, Atom<QueueProgress> held)
        => from finished in Finished(store, lease, new WorkOutcome.Complete())
           from progress in held.ValueIO
           from now in Clock
           from told in NoticeSender.Notify(
               settings.Notices,
               new QueueNotice.Complete(progress.Batch.Completed, now - progress.Started,
                   lease.Data.Entries.Zip(progress.Batch.Takes).Choose(static row => row.Second.Skipped.Map(reason => (Entry: row.First.Label, Reason: reason)))),
               settings.After.Map(_ => (Caption: LocalText.Of("Cancel").Local, Run: Act(doc, new RunAct.Stop()))))
           from after in settings.After.Traverse(static power => power.Run.Fork().Bind(static fork => After(Some(fork)))).As()
           select unit;

    private static IO<Unit> Finished(Store store, Lease<QueueJob, QueueProgress> lease, WorkOutcome outcome)
        => from finished in store.Run(lease.Finish(outcome))
           from beat in s_beats.SwapIO(static count => count + 1)
           select unit;

    private static Fin<Unit> Renewal(LeaseOutcome outcome)
        => outcome switch {
            LeaseOutcome.Applied => unit,
            LeaseOutcome.Cancelled => Errors.Cancelled,
            _ => Fault.Of(DataReason.Fenced, outcome),
        };

    // --- [JOBS]

    public static IO<Unit> Offered => IO.lift(static () => ignore(Session.StartAsync(Offering)));

    public static IO<Unit> Job(CommandRun run)
        => from keys in IO.lift((Variable(JobVariable), Variable(ParentVariable)).Apply(static (job, parent) => (Job: job, Parent: parent)).As())
           from keyed in IO.lift(() => Conversions.Present(Environment.GetEnvironmentVariable(keys.Job)))
           from path in keyed.Match(
               Some: static held => IO.lift(FilePath.From(held)),
               None: () => Prompt.Of("Render job file", new ValueRequest<string>(new Domain<string>.File(new FileRules(FileChoice.Open) { Kinds = [(nameof(QueueJob), Seq(".json"))] })))
                   .Ask(run.Document)
                   .Bind(static entered => IO.lift(FilePath.From(entered.Value))))
           from parent in IO.lift(Conversions.Present(Environment.GetEnvironmentVariable(keys.Parent))
               .Traverse(static text => int.TryParse(text, NumberStyles.None, CultureInfo.InvariantCulture, out int id) switch {
                   true => Fin.Succ(id),
                   false => Fault.Of(DarkroomReason.ProcessId, text),
               })
               .As())
           from job in QueueJob.Read(path)
           from settings in Settings
           from link in IO.lift(static () => new TraceLink(ProcessEnvironment.Extract(Session.Activities.Map(static activities => activities.Name).ToOption()), ActivityKind.Consumer))
           from started in IO.lift(() => ignore(Session.StartAsync(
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
           from stale in Stored(settings, store => store.Run(Work.Inspect(
               Renders, QueueJob.Codec, QueueProgress.Codec, Some(new WorkFilter(Status: Some(WorkStatus.Leased), StaleAfter: Some(settings.Heartbeat.Silence))))))
           from reclaimed in stale
               .Filter(item => item.Owner.Exists(owner => string.Equals(owner.Host, worker.Host, StringComparison.OrdinalIgnoreCase)))
               .MapM(item => item.Owner.Traverse(static owner => owner.IsLocalAlive()).As()
                   .Bind(alive => when(!alive.IfNone(noneValue: false), Release(settings, item.Id, new ReleaseAction.Reclaim(None))).As()))
           from items in Stored(settings, static store => store.Run(Work.Inspect(Renders, QueueJob.Codec, QueueProgress.Codec)))
           from posted in items
               .Filter(static item => item.Status is WorkStatus.Ready or WorkStatus.Cancelled && item.Checkpoint.IsSome)
               .MapM(item => NoticeSender.Notify(
                   settings.Notices with { Topic = None },
                   new QueueNotice.Stopped(item.Checkpoint.Map(static progress => progress.Batch.Completed).IfNone(0L)),
                   Some((Caption: LocalText.Of("Resume").Local, Run: IO.lift(static () => Conversions.Required(RhinoDoc.ActiveDoc)).Bind(static doc => Act(doc, new RunAct.Resume()))))))
           select unit;

    // --- [STORE]

    private static IO<T> Stored<T>(QueueSettings settings, Func<Store, IO<T>> body)
        => IO.lift(static () => Session.PlugIn.Bind(static plugIn => FilePath.From(Path.Join(Directory.CreateDirectory(plugIn.SettingsDirectory).FullName, "queue.db"))))
            .Bind(path => new SqliteAddress(Path: Some(path), BusyTimeout: Some(settings.Heartbeat.Interval / 2)).Use(Clock, body));

    private static Operation<WriteOutcome<WorkId>> Enqueued(QueueJob job, string partition, QueueSettings settings, Instant now)
        => Work.Enqueue(Renders, partition, job, QueueJob.Codec, settings.Retries + 1, job.Priority, Waited(job.Starts, now), Some(new Dedupe(partition)));

    private static Option<NodaTime.Duration> Waited(Option<LocalTime> at, Instant now)
        => at.Bind(time => Seq(0, 1)
            .Map(days => Zone.AtLeniently(now.InZone(Zone).Date.PlusDays(days).At(time)).ToInstant())
            .Find(start => start > now)
            .Map(start => start - now));

    private static IO<Unit> After(Option<ForkIO<Unit>> next)
        => s_after.Exchange(_ => next).Bind(static prior => prior.Traverse(static fork => fork.Cancel).As()).Map(static _ => unit);

    private static DocumentSource Opened(QueueJob job)
        => job.Model.Match<DocumentSource>(Some: static model => new DocumentSource.Window(model) { Close = true }, None: () => new DocumentSource.Keyed(job.Document));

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

    [LoggerMessage(Level = LogLevel.Warning, Message = "render queue take {Take} skipped: {Reason}")]
    private static partial void Skipped(ILogger logger, int take, string reason);

    [LoggerMessage(LogLevel.Information, "render queue take {Take} frame {Frame}: setup {Setup}, render {Render}, save {Save}, peak footprint {Peak} bytes, {Estimate}")]
    private static partial void Rendered(ILogger logger, int take, int? frame, NodaTime.Duration setup, NodaTime.Duration render, NodaTime.Duration save, long peak, string estimate);
}
