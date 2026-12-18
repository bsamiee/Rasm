using System.ComponentModel.DataAnnotations;
using System.Diagnostics;
using System.Drawing;
using System.Globalization;
using Darkroom.Interface;
using Darkroom.Looks;
using NodaTime;
using Rasm.Data;
using Rasm.Data.Files;
using Rasm.Data.Records;
using Rasm.Data.Sqlite;
using Rasm.Hosting;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.RhinoCommon.Viewport.Cameras;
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
        DomainRule.Of(static (QueueSettings settings) => settings.After,
            static _ => Seq<MachinePower>(new MachinePower.Sleep(), new MachinePower.ShutDown(NodaTime.Duration.FromMinutes(1)))),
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

    internal sealed record Patch(QueuedRender Entry, Rectangle Region) : RunAct;

    internal sealed record Pause : RunAct;

    internal sealed record Continue : RunAct;

    internal sealed record Retry(Guid Entry) : RunAct;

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

    private static readonly Atom<HashMap<WorkId, TaskCompletionSource<Unit>>> s_restarts = Atom(HashMap<WorkId, TaskCompletionSource<Unit>>());
    private static readonly Ref<HashMap<WorkId, HashSet<Guid>>> s_retries = Ref(HashMap<WorkId, HashSet<Guid>>());
    private static readonly Atom<long> s_beats = Atom(0L);
    private static readonly Ref<Option<ForkIO<Unit>>> s_after = Ref(Option<ForkIO<Unit>>.None);

    private static IO<QueueSettings> Settings => DarkroomSettings.Stored.Read.Map(static settings => settings.Queue);

    private static IO<Instant> Clock => IO.lift(static () => DarkroomPlugIn.Now);

    // --- [READS]

    public static ReadModel<RunReading> Reading { get; } = new(RenderQueue.Marks, Read) {
        AllDocuments = HostEvent.Of(s_beats).Signal()
            + HostEvent.Of(new Source<Unit>(SourceT.foreverM(Settings.Bind(static settings => IO.yieldFor(settings.Heartbeat.Interval.ToTimeSpan()))))),
    };

    private static Operation<Seq<WorkItem<QueueJob, QueueProgress>>> Items(WorkFilter? filter = null) => Work.Inspect(Renders, QueueJob.Codec, QueueProgress.Codec, Optional(filter));

    private static IO<Unit> Release(QueueSettings settings, WorkId id, ReleaseAction action) => Stored(settings, store => store.Run(Work.Release(Renders, id, action))).Map(unit);

    private static IO<RunReading> Read(RhinoDoc doc)
        => from settings in Settings
           from queue in RenderQueue.Read(doc)
           from job in QueueJob.Of(doc, queue)
           from items in Stored(settings, static store => store.Run(Items()))
           from now in Clock
           from belongs in IO.lift(() => Belongs(doc)).OnMainThread
           let groups = items.Partition(item => belongs(item.Data))
           let own = groups.First
           let work = own.Filter(static item => item.Status is WorkStatus.Leased).Last
               || own.Filter(static item => item.Status is WorkStatus.Ready).Last || own.Last
           from alive in work.Filter(static item => item.Status is WorkStatus.Leased).Traverse(item => Alive(item, settings, now)).As()
           from other in Other(groups.Second, settings, now)
           from session in Current(doc)
           from state in session.Traverse(static held => held.State).As()
           let busy = alive.Exists(static current => current)
           from planned in busy || session.IsSome ? IO.pure((Names: Seq<OutputName>(), Findings: new RenderFindings([]), RequiredBytes: 0L))
               : (from plan in QueuePlan.Of(doc, job, settings)
                  from checkedPlan in QueueChecks.Measured(plan, job, queue.Target, settings, other.IsSome ? Seq(StandardCheck.RhinoIdle) : [])
                  select (Names: plan.Names.Bind(static row => row.Names), checkedPlan.Findings, checkedPlan.RequiredBytes))
                   | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled), static error => IO.pure((Names: Seq<OutputName>(),
                       Findings: new RenderFindings([new RenderFinding(CheckGrade.Refusal, error)]), RequiredBytes: 0L)))
           from retries in atomicIO(() => work.Bind(item => s_retries.Value.Find(item.Id)))
           from restarts in s_restarts.ValueIO
           from kept in KeptFrames.Held(queue.Entries.Map(static entry => entry.Id))
           select new RunReading(work, busy, work.Bind(item => item.Checkpoint.Map(progress => QueueEstimate.Of(item.Data, progress, now, sampled: false))),
               planned.Findings, job.Entries.Map(static entry => entry.Id).Strict()) {
               Retrying = retries,
               PlannedFrames = job.Entries.Sum(static entry => (long)entry.Frames),
               PlannedBytes = planned.RequiredBytes,
               Names = planned.Names,
               Kept = kept,
               Settings = settings,
               OtherDocument = other,
               Paused = state.Exists(static held => held.Status is RenderStatus.Paused) || work.Exists(item => restarts.ContainsKey(item.Id)),
               CanPause = state.Exists(static held => held.CanPause),
           };

    private static IO<Option<OtherRunSummary>> Other(Seq<WorkItem<QueueJob, QueueProgress>> items, QueueSettings settings, Instant now)
        => items.Filter(static item => item.Status is WorkStatus.Leased)
            .MapM(item => Alive(item, settings, now).Bind(alive => IO.lift(() =>
                from open in Conversions.Rows(RhinoDoc.OpenDocuments(includeHeadless: false)).Find(candidate => alive && Belongs(candidate)(item.Data))
                let progress = item.Checkpoint.IfNone(() => new QueueProgress(now, new BatchProgress([])))
                let estimate = QueueEstimate.Of(item.Data, progress, now, sampled: false)
                from active in progress.Rendering.Bind(id => item.Data.Entries.Find(entry => entry.Id == id)) || item.Data.Entries.Head
                select new OtherRunSummary(open.RuntimeSerialNumber, open.Name, active,
                    estimate.Completed, estimate.Total, estimate.Prediction.Map(static prediction => prediction.Finish))).OnMainThread))
            .Map(static rows => rows.Somes().Head);

    private static IO<Option<RenderSession>> Current(RhinoDoc doc)
        => IO.lift(() => RenderJob.Running(doc)).OnMainThread.Bind(running => running.Traverse(static job => RenderSession.Latest(job.Renderer)).As())
            .Bind(found => IO.lift(() => found.Flatten().Filter(session => session.Document.Exists(owner => owner.RuntimeSerialNumber == doc.RuntimeSerialNumber))).OnMainThread);

    private static IO<bool> Alive(WorkItem<QueueJob, QueueProgress> item, QueueSettings settings, Instant now)
        => item.Owner
            .Filter(_ => item.HeartbeatAt.Exists(beat => now - beat < settings.Heartbeat.Silence))
            .Traverse(static owner => owner.IsLocalAlive() | @catch(static error => error.IsType<Fault<DataReason>>(), static _ => IO.pure(value: false)))
            .As()
            .Map(static alive => alive.IfNone(noneValue: false));

    // --- [ACTS]

    public static IO<Unit> Act(RhinoDoc doc, RunAct act)
        => act switch {
            RunAct.Now now => Previewed(doc, now.Entry, None),
            RunAct.Patch patch => Previewed(doc, patch.Entry, Some(patch.Region)),
            RunAct.Start start => RenderQueue.Read(doc).Bind(queue => Started(doc, queue, start.Target)),
            RunAct.Resume => Read(doc).Bind(reading => IO.lift(reading.Work.Filter(_ => reading.Interrupted && !reading.Running)
                .ToFin(Fault.Of(DarkroomReason.Missing, act))).Bind(item => Resumed(item, reading.Settings))),
            RunAct.Retry retry => Retried(doc, retry.Entry),
            RunAct.Pause or RunAct.Continue or RunAct.Stop => Controlled(doc, act).OnMainThread,
        };

    public static IO<Unit> ActivateOther(uint documentSerial)
        => IO.lift(() => Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(documentSerial), subject: documentSerial))
            .Bind(doc => IO.lift(() => RhinoApp.SetFocusToMainWindow(doc))).OnMainThread;

    public static IO<Unit> QueueAfterOther(RhinoDoc doc, RenderQueue queue) => Read(doc).Bind(reading => Started(doc, queue, new QueueTarget.Here(), reading.OtherDocument));

    private static IO<Unit> Controlled(RhinoDoc doc, RunAct act)
        => from settings in Settings
           from items in Stored(settings, static store => store.Run(Items()))
           from belongs in IO.lift(() => Belongs(doc)).OnMainThread
           let own = items.Filter(item => belongs(item.Data))
           let active = own.Filter(static item => item.Status is WorkStatus.Leased).Last
           from session in Current(doc)
           from action in act is RunAct.Stop
               ? (from cancelled in (active || own.Filter(static item => item.Status is WorkStatus.Ready).Last)
                      .Traverse(item => Release(settings, item.Id, new ReleaseAction.Cancel())).As()
                  from stopped in session.Traverse(static held => held.Stop).As()
                  from cleared in After(None)
                  select unit)
               : (from item in IO.lift(active.ToFin(Fault.Of(DarkroomReason.Missing, act)))
                  from restart in s_restarts.ValueIO.Map(gates => gates.Find(item.Id))
                  from controlled in restart.Match(
                      Some: gate => act is RunAct.Continue ? IO.lift(() => ignore(gate.TrySetResult(unit))) : unitIO,
                      None: () => Toggled(item.Id, session, act))
                  select unit)
           from changed in s_beats.SwapIO(static count => count + 1)
           select unit;

    private static IO<Unit> Toggled(WorkId id, Option<RenderSession> session, RunAct act)
        => from held in IO.lift(session.ToFin(Fault.Of(DarkroomReason.Missing, act)))
           from state in held.State
           from toggled in act is RunAct.Continue || state.CanPause ? held.SetPaused(act is RunAct.Pause) : Restarted(id, held)
           select toggled;

    private static IO<Unit> Restarted(WorkId id, RenderSession held)
        => (from gate in IO.lift(static () => new TaskCompletionSource<Unit>(TaskCreationOptions.RunContinuationsAsynchronously))
            from gates in s_restarts.SwapIO(current => current.TryAdd(id, gate))
            from stopped in when(gates.Find(id) == Some(gate), held.Stop | @catch(error => Withdrawn(id, gate) >> IO.fail<Unit>(error))).As()
            select unit).Uninterrupted;

    private static IO<Unit> Withdrawn(WorkId id, TaskCompletionSource<Unit> gate) => s_restarts.SwapIO(current => current.Find(id) == Some(gate) ? current.Remove(id) : current).Map(unit);

    private static IO<Unit> Released(WorkId id) => s_restarts.SwapIO(gates => gates.Remove(id)).Map(unit);

    private static IO<Unit> Retried(RhinoDoc doc, Guid id)
        => from reading in Read(doc)
           from work in IO.lift(reading.Work.ToFin(Fault.Of(DarkroomReason.Missing, id)))
           from prior in IO.lift(work.Checkpoint.ToFin(Fault.Of(DarkroomReason.Missing, id)))
           from skipped in IO.lift(reading.TakeOf(id).Filter(static take => take.SkippedAt.IsSome).ToFin(Fault.Of(DarkroomReason.Missing, id)))
           from started in work.Status switch {
               WorkStatus.Leased => s_retries.Exchange(active => active.Map((key, entries) => key == work.Id ? entries.TryAdd(id) : entries))
                   .Bind(active => IO.lift(Fault.Unless(active.ContainsKey(work.Id), DarkroomReason.Missing, work.Id)))
                   .Bind(_ => s_beats.SwapIO(static count => count + 1)).Map(unit),
               WorkStatus.Completed => RenderQueue.Read(doc).Bind(current => Started(doc, current with { Entries = work.Data.Entries, Starts = None },
                   new QueueTarget.Here(), continuation: Some(prior with { Batch = Reopened(work.Data, prior.Batch, [id]), Rendering = Some(id) }))),
               _ => IO.fail<Unit>(Fault.Of(DarkroomReason.Missing, id)),
           }
           select started;

    private static BatchProgress Reopened(QueueJob job, BatchProgress progress, HashSet<Guid> requested)
        => new(progress.Takes.Map((take, index) => take.SkippedAt.IsSome && requested.Contains(job.Entries[index].Id)
            ? take with { SkippedAt = None, Attempts = 0 } : take).Strict());

    private static IO<Unit> Started(RhinoDoc doc, RenderQueue queue, QueueTarget target, Option<OtherRunSummary> after = default, Option<QueueProgress> continuation = default)
        => from settings in Settings
           from draft in QueueJob.Of(doc, queue)
           let requested = draft with { DeliverOnComplete = target is QueueTarget.JobFile, Continuation = continuation }
           from plan in QueuePlan.Of(doc, requested, settings)
           from findings in QueueChecks.Find(plan, requested, target, settings, after.IsSome ? Seq(StandardCheck.RhinoIdle) : [])
           let missing = findings.Found.Filter(static finding => finding.Grade is CheckGrade.Refusal && finding.Asset.IsSome && finding.Job.IsSome)
           let blocked = toHashSet(missing.Choose(static finding => finding.Job))
           let job = requested with {
               Entries = requested.Entries.Map(static (entry, index) => (entry, index))
               .Choose(row => Conversions.Present(!blocked.Contains(row.index), row.entry)),
           }
           from accepted in IO.lift(continuation.IsSome || job.Entries.IsEmpty
               ? findings.Accepted : new RenderFindings(findings.Found.Filter(finding => !missing.Exists(ignored => ignored == finding))).Accepted)
           from nonempty in IO.lift(() => Fault.Unless(!job.Entries.IsEmpty, DarkroomReason.NoActiveEntries, doc.Name)).OnMainThread
           from cautioned in IO.lift(() => Session.Logger.Iter(logger => findings.Found
               .Filter(static found => found.Grade is CheckGrade.Caution || found.Asset.IsSome)
               .Iter(found => Cautioned(logger, found.Reason.Message))))
           from ran in target switch {
               QueueTarget.Here => Submitted(doc, job, settings, after.Bind(static other => other.Finish)),
               QueueTarget.JobFile file => job.Packed(doc, file.Folder, file.Stem).Map(unit),
               QueueTarget.OtherRhino other => HandedOver(doc, job, other, settings),
           }
           select unit;

    // --- [PREVIEWS]

    private static IO<Unit> Previewed(RhinoDoc doc, QueuedRender draft, Option<Rectangle> requested)
        => from settings in Settings
           from queue in RenderQueue.Read(doc)
           let entry = queue.Equivalent(draft).Map(existing => draft with { Id = existing.Id }).IfNone(draft)
           from findings in RenderFindings.Of(new RenderPlan(doc, [entry.Job], []), Some(RenderCheck.Standard(settings.DiskReserve)))
           from accepted in IO.lift(findings.Accepted)
           from added in unless(queue.Entries.Exists(held => held.Id == entry.Id), RenderQueue.Of(doc).Write(new Rasm.UI.Editing.Commit<RenderQueue>(
               DarkroomWords.Write(LocalText.Culture, "Undo.View.Added", ("view", entry.Label)), current => current.Added(entry)))).As()
           let render = from stamp in DocumentEvents.Stamp(doc)
                        from patch in requested.Match(
                            Some: area => PatchArea(doc, entry, area, stamp),
                            None: static () => IO.pure(Option<(GradedFrame Prior, Rectangle Window)>.None))
                        from kept in patch.Match(
                            Some: part => Patched(doc, entry, part, settings, stamp),
                            None: () => (entry.Job with { Closes = false }).Run(doc, IO<Unit> (RenderSession session) =>
                                from stack in EffectList.State<DarkroomEffect, EffectChain>(doc)
                                from looks in LookLibrary.Of(doc).Read
                                from run in DarkroomEffect.Definition.Run(Some(doc), entry.Stack(looks.Head.IfNone(LookLibrary.Empty), stack))
                                from camera in new CameraSource.Rendered(Some(entry.View)).Read(doc)
                                from graded in use(GradedFrame.Open(run, session, camera))
                                from saved in KeptFrames.Keep(entry.Id, 0, graded, settings.KeptSide, Some(stamp))
                                select saved))
                        from selected in DarkroomState.Write(doc, view => view with { Entry = Some(entry.Id), Moment = 0 })
                        select unit
           from started in IO.lift(() => ignore(Session.StartAsync(render.Bracket().OnMainThread.Ensuring(s_beats.SwapIO(static count => count + 1).Map(unit)))))
           select unit;

    private static IO<Unit> Patched(RhinoDoc doc, QueuedRender entry, (GradedFrame Prior, Rectangle Window) part, QueueSettings settings, DocumentStamp stamp)
        => (entry.Job with {
            Start = new RenderStart.Region(entry.View.Target, new RenderRegion.Pixels(part.Window), RegionOutput.Window),
        }).Run(doc, session =>
            from result in use(KeptFrames.Patch(entry.Id, 0, part.Prior, session.Frame, part.Window, settings.KeptSide, Some(stamp)))
            let percent = double.Round(100d * part.Window.Width * part.Window.Height / result.Extent.Width / result.Extent.Height, MidpointRounding.ToEven)
            from told in IO.lift(() => RhinoApp.WriteLine(DarkroomWords.Write(LocalText.Culture, "Notice.Render.Partial", ("percent", percent)))).OnMainThread
            select unit);

    private static IO<Option<(GradedFrame Prior, Rectangle Window)>> PatchArea(RhinoDoc doc, QueuedRender entry, Rectangle region, DocumentStamp stamp)
        => from camera in new CameraSource.Port(entry.View.Target).Read(doc)
           let bounds = new Rectangle(System.Drawing.Point.Empty, camera.Pixels)
           let window = Rectangle.Intersect(bounds, Rectangle.Inflate(region, 32, 32))
           let possible = entry.Region is RenderRegion.Full && entry.Overscan == 0
               && (entry.Size is not RenderSize.Fixed size || size.Pixels == camera.Pixels)
               && window.Width > 0 && window.Height > 0 && (double)window.Width * window.Height <= 0.6 * bounds.Width * bounds.Height
           from prior in possible ? KeptFrames.Find(doc, entry.Id, 0, KeptSize.Print) : IO.pure(Option<GradedFrame>.None)
           from held in prior.Traverse(static frame => use(() => frame)).As()
           from tolerance in Tolerances.Read(doc)
           select held.Filter(frame => frame.Extent.Width == bounds.Width && frame.Extent.Height == bounds.Height
               && frame.Camera.Pixels == camera.Pixels && frame.Camera.Pose.Matches(camera.Pose, tolerance)
               && frame.Camera.Window == camera.Window && frame.Stamp.Exists(previous => !DocumentEvents.Diff(previous, stamp).Global))
               .Map(frame => (frame, window));

    private static IO<Unit> HandedOver(RhinoDoc doc, QueueJob job, QueueTarget.OtherRhino other, QueueSettings settings)
        => from saved in when(other.Quits, QueueChecks.Saved).As()
           from packed in job.Packed(doc, other.Folder, other.Stem)
           from partition in IO.lift(packed.Job.Partition)
           from now in Clock
           from queued in Stored(settings, store => store.Run(Enqueued(packed.Job, partition, settings, now)))
           from keys in IO.lift((Variable(JobVariable), Variable(ParentVariable)).Apply(static (job, parent) => (Job: job, Parent: parent)).As())
           from opened in RhinoProcess.Open(new RhinoStart {
               Hidden = true,
               BatchMode = true,
               Script = Some(Macro.Of(QueueCommands.RenderJob)),
               Environment = toHashMap(Seq((Key: keys.Job, Value: packed.File.To()))
                   + Conversions.Present(other.Quits, (Key: keys.Parent, Value: Environment.ProcessId.ToString(CultureInfo.InvariantCulture))).ToSeq()),
           })
           from quit in when(other.Quits, RhinoProcess.Quit.OnMainThread).As()
           select unit;

    private static IO<Unit> Resumed(WorkItem<QueueJob, QueueProgress> item, QueueSettings settings)
        => from released in (item.Status switch {
            WorkStatus.Cancelled or WorkStatus.DeadLettered => Some<ReleaseAction>(new ReleaseAction.Requeue(None)),
            WorkStatus.Leased => Some<ReleaseAction>(new ReleaseAction.Reclaim(Some(settings.Heartbeat.Silence))),
            _ => None,
        }).Traverse(action => Release(settings, item.Id, action)).As()
           from started in IO.lift(() => ignore(Session.StartAsync(Opened(item.Data).Use(doc => Worked(doc, item.Partition, settings)))))
           select unit;

    // --- [RUNS]

    private static IO<Unit> Submitted(RhinoDoc doc, QueueJob job, QueueSettings settings, Option<Instant> after)
        => from saved in job.Snapshot(doc)
           from partition in IO.lift(saved.Partition)
           from now in Clock
           from queued in Stored(settings, store => store.Run(Enqueued(saved, partition, settings, now, after)))
           from started in IO.lift(() => ignore(Session.StartAsync(Worked(doc, partition, settings))))
           select unit;

    private static IO<Unit> Worked(RhinoDoc doc, string partition, QueueSettings settings) {
        IO<Unit> work = Stored(settings, store =>
            from worker in WorkerId.Current
            from leased in Monad.recur(unit, _ => Leasing(doc, store, worker, partition, settings)).As()
            select unit);
        return After(None) >> (settings.KeepAwake ? MachinePower.Awake(nameof(Darkroom), work) : work);
    }

    private static IO<Next<Unit, Unit>> Leasing(RhinoDoc doc, Store store, WorkerId worker, string partition, QueueSettings settings)
        => store.Run(Operation.Transaction(scoped =>
                from live in scoped.Run(Items(new WorkFilter(Status: Some(WorkStatus.Leased))))
                from now in Clock
                from found in live.Exists(item => item.VisibleAt > now)
                    ? IO.pure(Seq<Lease<QueueJob, QueueProgress>>())
                    : scoped.Run(Work.Lease(Renders, worker, settings.Heartbeat.Silence, QueueJob.Codec, QueueProgress.Codec, partition: Some(partition)))
                select found))
            .Bind(found => found.Head.Match(
                Some: lease => Leased(doc, store, lease, settings).Map(static _ => Next.Loop<Unit, Unit>(unit)),
                None: () => store.Run(Items(new WorkFilter(Status: Some(WorkStatus.Ready))))
                    .Bind(rows => rows.Exists(item => string.Equals(item.Partition, partition, StringComparison.Ordinal))
                        ? IO.yieldFor(settings.Heartbeat.Interval.ToTimeSpan()).Map(static _ => Next.Loop<Unit, Unit>(unit))
                        : IO.pure(Next.Done<Unit, Unit>(unit)))));

    private static IO<Unit> Leased(RhinoDoc doc, Store store, Lease<QueueJob, QueueProgress> lease, QueueSettings settings)
        => from started in Clock
           from held in atomIO((lease.Resume || lease.Data.Continuation).IfNone(() => new QueueProgress(started, new BatchProgress([]))))
           from outcome in (from opened in s_retries.Exchange(active => active.AddOrUpdate(lease.Id, []))
                            from render in Scopes.Forked(Outcome(Ran(doc, store, lease, settings, held)))
                            from renewal in Scopes.Forked(Outcome(Renewed(store, lease, settings)))
                            from first in awaitAny(render, renewal)
                            select first).Bracket()
               .Ensuring(Released(lease.Id) >> s_retries.Exchange(active => active.Remove(lease.Id)).Map(unit))
           from environment in IO.env
           from ended in outcome.Match(
               Some: error => (environment.Token.IsCancellationRequested, error.Is(Errors.Cancelled), DataReason.Fenced.IsCauseOf(error)) switch {
                   (true, _, _) => IO.fail<Unit>(error),
                   (false, true, _) => Finished(store, lease, new WorkOutcome.Cancel())
                       >> NoticeSender.Default.Notify(settings.Notices, Stopped(lease.Data, held.Value)),
                   (false, false, true) => NoticeSender.Default.Notify(settings.Notices, new QueueNotice.Failed(error)),
                   (false, false, false) =>
                       from finished in Finished(store, lease, new WorkOutcome.Retry(settings.Delay, Some(error.Message)))
                       from items in store.Run(Items(new WorkFilter(Id: Some(lease.Id))))
                       from told in when(
                           items.Exists(static item => item.Status is WorkStatus.DeadLettered),
                           NoticeSender.Default.Notify(settings.Notices, new QueueNotice.RetriesExhausted(lease.Attempt, error.Message))).As()
                       select unit,
               },
               None: () => Succeeded(doc, store, lease, settings, held))
           select ended;

    private static IO<Option<Error>> Outcome(IO<Unit> run) => run.Map(static _ => Option<Error>.None) | @catch(static error => IO.pure(Some(error)));

    private static QueueNotice.Stopped Stopped(QueueJob job, QueueProgress progress) {
        Seq<(QueuedRender Entry, Option<TakeProgress> Take)> entries = job.Entries.Map((entry, index) => (Entry: entry, Take: progress.Batch.Takes.At(index)));
        Seq<(QueuedRender Entry, Option<TakeProgress> Take)> pending = entries.Filter(static row =>
            !row.Take.Exists(take => take.SkippedAt.IsSome || take.Frames.Count >= row.Entry.Frames));
        Option<(QueuedRender Entry, Option<TakeProgress> Take)> next = pending.Find(row => progress.Rendering == Some(row.Entry.Id)) || pending.Head;
        return new QueueNotice.Stopped(entries.Filter(static row => row.Take.Exists(take => take.Frames.Count >= row.Entry.Frames)).Count, entries.Count,
            next.Map(static row => row.Entry.Frames is 1 ? row.Entry.Label : DarkroomWords.Write(LocalText.Culture, "Run.Next",
                ("frame", row.Take.Map(static take => take.Frames.Count + 1).IfNone(1)), ("view", row.Entry.Label))));
    }

    private static IO<Unit> Ran(RhinoDoc doc, Store store, Lease<QueueJob, QueueProgress> lease, QueueSettings settings, Atom<QueueProgress> held)
        => QueuePlan.Of(doc, lease.Data, settings).OnMainThread.Bind(plan =>
            (from findings in QueueChecks.Find(plan, lease.Data with { Continuation = Some(held.Value) }, new QueueTarget.Here(), settings)
             from accepted in IO.lift(findings.Accepted)
             select unit).OnMainThread >>
            Progresses.Metered<Unit>(new ProgressScope.AllDocuments(), nameof(Darkroom), plan.Batch.Frames, meter => Batched(doc, store, lease, settings, held, plan, meter)));

    private static IO<Unit> Batched(
        RhinoDoc doc, Store store, Lease<QueueJob, QueueProgress> lease, QueueSettings settings, Atom<QueueProgress> held, QueuePlan plan, WorkProgress<Unit> meter) {
        Func<BatchEvent, IO<Unit>> report = Reported(store, lease, held, meter);
        IO<BatchProgress> Run(RenderBatch batch)
            => Monad.recur(unit, _ => held.ValueIO
                .Bind(progress => batch.Run(doc, report, Some(progress.Batch)).OnMainThread)
                .Map(static progress => Next.Done<Unit, BatchProgress>(progress))
                | @catch(error => error.Is(Errors.Cancelled) && s_restarts.Value.ContainsKey(lease.Id), _ =>
                    from gate in s_restarts.ValueIO.Bind(gates => IO.lift(gates.Find(lease.Id).ToFin(Errors.Cancelled)))
                    from resumed in Session.Waited(gate.Task.WaitAsync)
                    from released in Released(lease.Id)
                    select Next.Loop<Unit, BatchProgress>(unit))).As();

        return from announced in when(lease.Attempt is 1 && lease.Resume.IsNone,
                   NoticeSender.Default.Notify(settings.Notices, new QueueNotice.Started(plan.Batch.Takes.Count, plan.Batch.Frames))).As()
               from estimated in when(settings.SampleEstimate && lease.Resume.IsNone && lease.Data.Continuation.IsNone,
                   from sampled in Run(plan.Sampled)
                   from progress in held.ValueIO
                   from now in Clock
                   from told in NoticeSender.Default.Notify(settings.Notices, new QueueNotice.Estimate(QueueEstimate.Of(lease.Data, progress, now, sampled: true)))
                   select unit).As()
               from completed in Monad.recur(unit, _ =>
                   from batch in Run(plan.Batch)
                   from pending in s_retries.Exchange(active => active.Find(lease.Id).Exists(static entries => !entries.IsEmpty)
                       ? active.AddOrUpdate(lease.Id, []) : active.Remove(lease.Id))
                   let requested = pending.Find(lease.Id).IfNone([])
                   from next in requested.IsEmpty ? IO.pure(Next.Done<Unit, BatchProgress>(batch))
                       : report(new BatchEvent.Progressed(Reopened(lease.Data, batch, requested))).Map(static _ => Next.Loop<Unit, BatchProgress>(unit))
                   select next).As()
               from delivered in when(lease.Data.DeliverOnComplete, lease.Data.Deliver(doc, completed)).As()
               select unit;
    }

    private static Func<BatchEvent, IO<Unit>> Reported(Store store, Lease<QueueJob, QueueProgress> lease, Atom<QueueProgress> held, WorkProgress<Unit> meter) {
        TakeProgress Complete(TakeProgress take, int index) => take.FinishedAt.IsSome && take.Frames.Count < lease.Data.Entries[index].Frames ? take with { FinishedAt = None, Attempts = 0 } : take;

        IO<Unit> Checkpoint(Func<QueueProgress, QueueProgress> change)
            => from progress in held.SwapIO(change)
               from outcome in Updated(store, lease.Checkpoint(progress))
               from accepted in IO.lift(Renewal(outcome))
               from beat in s_beats.SwapIO(static count => count + 1)
               from reported in IO.lift(() => meter.Report((progress.Batch.Completed, progress.Rendering
                   .Bind(id => lease.Data.Entries.Find(entry => entry.Id == id))
                   .Map(entry => DarkroomWords.Write(LocalText.Culture, "Run.StatusBar", ("owner", nameof(Darkroom)), ("view", entry.Label)))
                   .IfNone(nameof(Darkroom)))))
               select unit;

        return happened => happened switch {
            BatchEvent.Rendering start => Checkpoint(was => was with { Rendering = Some(lease.Data.Entries[start.Take].Id) }),
            BatchEvent.Deferred => unitIO,
            BatchEvent.Skipped { Take: var take, Reason: var reason } => IO.lift(() => Session.Logger.Iter(logger => Skipped(logger, take, reason.Message))),
            BatchEvent.Saved { Take: var take, Moment: var moment, Timing: var timing } =>
                from usage in ProcessUsage.Read()
                from progress in held.SwapIO(was => was with { Peak = long.Max(was.Peak, usage.PeakBytes) })
                from now in Clock
                from logged in IO.lift(() => Session.Logger.Filter(static logger => logger.IsEnabled(LogLevel.Information)).Iter(logger =>
                    Rendered(logger, take, moment.Number.Map(static number => number.To()).ToNullable(), timing.Setup, timing.Render, timing.Save,
                        progress.Peak, QueueEstimate.Of(lease.Data, progress, now, sampled: false).Description(DarkroomPlugIn.Zone, LocalText.Culture))))
                select unit,
            BatchEvent.Progressed advanced => Checkpoint(was => was with {
                Batch = new BatchProgress(advanced.Progress.Takes.Map(Complete).Strict()),
            }),
        };
    }

    private static IO<Unit> Renewed(Store store, Lease<QueueJob, QueueProgress> lease, QueueSettings settings)
        => (from waited in IO.yieldFor(settings.Heartbeat.Interval.ToTimeSpan())
            from outcome in Updated(store, lease.Renew(settings.Heartbeat.Silence))
            from renewed in IO.lift(Renewal(outcome))
            select unit).Repeat();

    // --- [ENDINGS]

    private static IO<Unit> Succeeded(RhinoDoc doc, Store store, Lease<QueueJob, QueueProgress> lease, QueueSettings settings, Atom<QueueProgress> held)
        => from finished in Finished(store, lease, new WorkOutcome.Complete())
           from released in lease.Data.ReleaseSnapshot | @catch(static error => !error.Is(Errors.Cancelled), static error => IO.lift(() => Session.Failed(error)))
           from progress in held.ValueIO
           from now in Clock
           let rows = lease.Data.Entries.Zip(progress.Batch.Takes).Strict()
           let ready = rows.Filter(static row => row.Second.Frames.Count == row.First.Frames && row.Second.SkippedAt.IsNone)
           let skipped = rows.Choose(static row => row.Second.Skipped.Map(reason => (Entry: row.First.Label, Reason: reason)))
           let retried = ready.Choose(static row => row.Second.PriorFailure.Map(reason => (Entry: row.First.Label, Reason: reason))).Head
           from image in ready.Head.Filter(_ => settings.Notices.Phone && settings.Notices.Topic.IsSome).Match(
               Some: row => (from looks in LookLibrary.Of(doc).Read
                             from stack in EffectList.State<DarkroomEffect, EffectChain>(doc)
                             from picture in KeptFrames.PhonePicture(doc, row.First, row.First.Stack(looks.Head.IfNone(LookLibrary.Empty), stack))
                             select picture).OnMainThread
                   | @catch(static error => !error.Is(Errors.Cancelled), static error => IO.lift(() => Session.Failed(error)).Map(Option<(string, ReadOnlyMemory<byte>)>.None)),
               None: static () => IO.pure(Option<(string, ReadOnlyMemory<byte>)>.None))
           from pending in store.Run(Items())
           let after = settings.After.Filter(_ => !pending.Exists(static item => item.Status is WorkStatus.Leased or WorkStatus.Ready))
           from told in NoticeSender.Default.Notify(settings.Notices,
               new QueueNotice.Complete(ready.Count, rows.Count, progress.Batch.Completed, now - progress.Started, skipped, retried, image),
               after.Map(static _ => (Caption: DarkroomWords.Write(LocalText.Culture, "Picture.Cancel"), Run: After(None))))
           from powered in after.Traverse(static power => power.Run.Fork().Bind(static fork => After(Some(fork)))).As()
           select unit;

    private static IO<Unit> Finished(Store store, Lease<QueueJob, QueueProgress> lease, WorkOutcome outcome)
        => from finished in Updated(store, lease.Finish(outcome))
           from accepted in IO.lift(outcome is WorkOutcome.Cancel && finished is LeaseOutcome.Cancelled ? unit : Renewal(finished))
           from beat in s_beats.SwapIO(static count => count + 1)
           select unit;

    private static IO<LeaseOutcome> Updated(Store store, Operation<LeaseOutcome> update) => store.Run(update).RepeatWhile(static result => result is LeaseOutcome.Busy);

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
               None: () => Prompt.Of(DarkroomWords.Write(LocalText.Culture, "Queue.JobFilePrompt"),
                   new ValueRequest<string>(new Domain<string>.File(new FileRules(FileChoice.Open) { Kinds = [(nameof(QueueJob), Seq(".json"))] })))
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
           from link in IO.lift(static () => new TraceLink(
               ProcessEnvironment.Extract(Session.Activities.Map(static activities => activities.Name).ToOption()), ActivityKind.Consumer))
           from started in IO.lift(() => ignore(Session.StartAsync(
               from exited in parent.Traverse(Exited).As()
               from partition in IO.lift(job.Partition)
               from now in Clock
               from queued in Stored(settings, store => store.Run(Enqueued(job, partition, settings, now)))
               from worked in Opened(job).Use(doc => Worked(doc, partition, settings))
               from quit in when(keyed.IsSome, RhinoProcess.Quit.OnMainThread).As()
               select unit,
               nameof(Job),
               Some(link))))
           select unit;

    private static IO<Unit> Offering
        => from settings in Settings
           from items in Stored(settings, static store => store.Run(Items()))
           from now in Clock
           from worker in WorkerId.Current
           from reclaimed in items.Filter(item => item.Status is WorkStatus.Leased
                   && item.Owner.Exists(owner => string.Equals(owner.Host, worker.Host, StringComparison.OrdinalIgnoreCase)))
               .MapM(item => item.Owner.Traverse(static owner => owner.IsLocalAlive()).As()
                   .Bind(alive => when(!alive.Exists(static current => current), Release(settings, item.Id, new ReleaseAction.Reclaim(None))).As()))
           from found in Stored(settings, static store => store.Run(Items()))
           from posted in found.Filter(static item => item.Status is WorkStatus.Ready || (item.Status is WorkStatus.Cancelled && item.Checkpoint.IsSome))
               .Filter(item => !found.Exists(later => string.Equals(later.Partition, item.Partition, StringComparison.Ordinal) && later.UpdatedAt > item.UpdatedAt))
               .MapM(item => NoticeSender.Default.Notify(settings.Notices with { Here = true, Phone = false },
                   Stopped(item.Data, item.Checkpoint.IfNone(() => new QueueProgress(now, new BatchProgress([])))),
                   Some((Caption: DarkroomWords.Write(LocalText.Culture, "Run.Resume"), Run: Resumed(item, settings)))))
           select unit;

    // --- [STORE]

    private static IO<T> Stored<T>(QueueSettings settings, Func<Store, IO<T>> body)
        => IO.lift(static () => Session.PlugIn.Bind(static plugIn => FilePath.From(Path.Join(Directory.CreateDirectory(plugIn.SettingsDirectory).FullName, "queue.db"))))
            .Bind(path => new SqliteAddress(Path: Some(path), BusyTimeout: Some(settings.Heartbeat.Interval / 2)).Use(Clock, body));

    private static Operation<WriteOutcome<WorkId>> Enqueued(QueueJob job, string partition, QueueSettings settings, Instant now, Option<Instant> after = default)
        => Work.Enqueue(Renders, partition, job, QueueJob.Codec, settings.Retries + 1, job.Priority,
            Delay(job.Starts, now, after),
            Some(new Dedupe(partition)));

    internal static Option<NodaTime.Duration> Delay(Option<LocalTime> at, Instant now, Option<Instant> after)
        => (at.Bind(time => Seq(0, 1)
            .Map(days => DarkroomPlugIn.Zone.AtLeniently(now.InZone(DarkroomPlugIn.Zone).Date.PlusDays(days).At(time)).ToInstant())
            .Find(start => start > now)
            .Map(start => start - now)).ToSeq() + after.Filter(finish => finish > now).Map(finish => finish - now).ToSeq()).Max<Seq, NodaTime.Duration>();

    private static IO<Unit> After(Option<ForkIO<Unit>> next) => s_after.Exchange(_ => next).Bind(static prior => prior.Traverse(static fork => fork.Cancel).As()).Map(static _ => unit);

    private static DocumentSource Opened(QueueJob job)
        => job.Model.Match<DocumentSource>(
            Some: static model => new DocumentSource.Window(model),
            None: () => new DocumentSource.Keyed(job.Document));

    private static Func<QueueJob, bool> Belongs(RhinoDoc doc) {
        uint serial = doc.RuntimeSerialNumber;
        return Conversions.Present(doc.Path).Bind(static path => FilePath.From(path).ToOption()).Match<Func<QueueJob, bool>>(
            Some: path => job => job.Model == Some(path) || job.Origin == Some(path),
            None: () => job => job.Origin.IsNone && job.Document == serial);
    }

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
    private static partial void Rendered(ILogger logger, int take, int? frame, NodaTime.Duration setup,
        NodaTime.Duration render, NodaTime.Duration save, long peak, string estimate);
}
