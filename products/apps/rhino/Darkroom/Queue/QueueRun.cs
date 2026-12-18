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
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render.Content;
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
    private static readonly Atom<HashMap<WorkId, TaskCompletionSource<Unit>>> s_stops = Atom(HashMap<WorkId, TaskCompletionSource<Unit>>());
    private static readonly Atom<HashMap<WorkId, (QueueJob Job, RhinoDoc Document)>> s_executions = Atom(HashMap<WorkId, (QueueJob, RhinoDoc)>());
    private static readonly Atom<long> s_beats = Atom(0L);
    private static readonly Ref<Option<ForkIO<Unit>>> s_after = Ref(Option<ForkIO<Unit>>.None);

    private static IO<QueueSettings> Settings => DarkroomSettings.Stored.Read.Map(static settings => settings.Queue);

    private static IO<Instant> Clock => IO.lift(static () => DarkroomPlugIn.Now);

    // --- [READS]

    public static ReadModel<RunReading> Reading { get; } = new(RenderQueue.Marks
        + ContentEvent.Family.Of<ContentEvent>().Marks()
        + DocumentEvents.BlocksChanged.Marks() + DocumentEvents.MaterialsChanged.Marks()
        + DocumentEvents.PropertiesChanged.Marks() + DocumentEvents.Saved.Marks(), Read) {
        AllDocuments = HostEvent.Of(s_beats).Signal() + RenderJob.Changed
            + KeptFrames.Changed.Signal()
            + RenderingEvent.Events.Of<RenderingEvent.EngineStateChanged>().Signal()
            + HostEvent.Of(new Source<Unit>(SourceT.foreverM(Settings.Bind(static settings => IO.yieldFor(settings.Heartbeat.Interval.ToTimeSpan()))))),
    };

    private static Operation<Seq<WorkItem<QueueJob, QueueProgress>>> Items(WorkFilter? filter = null) => Work.Inspect(Renders, QueueJob.Codec, QueueProgress.Codec, Optional(filter));

    private static string RetryQueue(WorkId batch) => $"{Renders}/{batch.To():N}";

    private static Operation<Seq<WorkItem<Guid, Guid>>> RetryRequests(WorkId batch)
        => Work.Inspect(RetryQueue(batch), DictionaryCodec.Info<Guid>(), DictionaryCodec.Info<Guid>(), new WorkFilter(Status: Some(WorkStatus.Ready)));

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
           from session in Current(doc, work.Filter(static item => item.Status is WorkStatus.Leased))
           from state in session.Traverse(static held => held.State).As()
           let busy = alive.Exists(static current => current)
           from planned in busy || session.IsSome ? IO.pure((Findings: new RenderFindings([]), RequiredBytes: 0L))
               : (from plan in QueuePlan.Inspect(doc, job, settings)
                  from checkedPlan in QueueChecks.Measured(plan, job, queue.Target, settings, other.IsSome ? Seq(StandardCheck.RhinoIdle) : [])
                  select checkedPlan)
                   | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled), static error => IO.pure((Findings: new RenderFindings([new RenderFinding(CheckGrade.Refusal, error) {
                           Job = error is Fault<DarkroomReason> fault ? fault.Index : None,
                       }]), RequiredBytes: 0L)))
           from retries in work.Filter(item => busy && item.Checkpoint.ForAll(static progress => !progress.RetrySealed))
               .Traverse(item => Stored(settings, store => store.Run(RetryRequests(item.Id)))
                   .Map(static pending => toHashSet(pending.Map(static request => request.Data)))).As()
           from restarts in s_restarts.ValueIO
           from kept in KeptFrames.Held((queue.Entries + work.Map(static row => row.Data.Entries).IfNone([])).Map(static entry => entry.Id).Distinct().Strict())
           select new RunReading(work, busy, work.Bind(item => item.Checkpoint.Map(progress => QueueEstimate.Of(item.Data, progress, now, sampled: false))),
               planned.Findings, job.Entries.Map(static entry => entry.Id).Strict()) {
               Retrying = retries,
               PlannedFrames = job.Entries.Sum(static entry => (long)entry.Frames),
               PlannedBytes = planned.RequiredBytes,
               Kept = kept,
               Settings = settings,
               OtherDocument = other,
               Paused = state.Exists(static held => held.Status is RenderStatus.Paused) || work.Exists(item => restarts.ContainsKey(item.Id)),
               CanPause = state.Exists(static held => held.CanPause),
               CurrentRender = state,
           };

    private static IO<Option<OtherRunSummary>> Other(Seq<WorkItem<QueueJob, QueueProgress>> items, QueueSettings settings, Instant now)
        => items.Filter(static item => item.Status is WorkStatus.Leased)
            .MapM(item => Alive(item, settings, now).Bind(alive => IO.lift(() =>
                from open in Origin(item.Data).Filter(_ => alive)
                let progress = item.Checkpoint.IfNone(() => new QueueProgress(now, new BatchProgress([])))
                let estimate = QueueEstimate.Of(item.Data, progress, now, sampled: false)
                from active in progress.Rendering.Bind(id => item.Data.Entries.Find(entry => entry.Id == id)) || item.Data.Entries.Head
                select new OtherRunSummary(open.RuntimeSerialNumber, open.Name, active,
                    estimate.Completed, estimate.Total, estimate.Prediction.Map(static prediction => prediction.Finish))).OnMainThread))
            .Map(static rows => rows.Somes().Head);

    private static IO<bool> Alive(WorkItem<QueueJob, QueueProgress> item, QueueSettings settings, Instant now)
        => item.Owner
            .Filter(_ => item.HeartbeatAt.Exists(beat => now - beat < settings.Heartbeat.Silence))
            .Traverse(static owner => owner.IsLocalAlive() | @catch(static error => error.IsType<Fault<DataReason>>(), static _ => IO.pure(value: false)))
            .As()
            .Map(static alive => alive.IfNone(noneValue: false));

    // --- [ACTS]

    public static IO<Unit> Act(RhinoDoc doc, RunAct act)
        => act switch {
            RunAct.Now now => Previewed(doc, now.Entry),
            RunAct.Patch patch => Previewed(doc, patch.Entry with {
                Id = Guid.CreateVersion7(), Region = new RenderRegion.Pixels(patch.Region), Active = false,
                Name = Some(DarkroomWords.Write(LocalText.Culture, "Pill.RegionName", ("view", patch.Entry.Label))),
            }),
            RunAct.Start start => RenderQueue.Read(doc).Bind(queue => Started(doc, queue, start.Target)),
            RunAct.Resume => Read(doc).Bind(reading => IO.lift(reading.Work.Filter(_ => reading.CanResume)
                .ToFin(Fault.Of(DarkroomReason.Missing, act))).Bind(item => Resumed(item, reading.Settings))),
            RunAct.Retry retry => Retried(doc, retry.Entry),
            RunAct.Pause or RunAct.Continue or RunAct.Stop => Controlled(doc, act).OnMainThread,
        };

    public static IO<Unit> ActivateOther(uint documentSerial)
        => from doc in IO.lift(() => Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(documentSerial), subject: documentSerial)).OnMainThread
           from focused in IO.lift(() => RhinoApp.SetFocusToMainWindow(doc)).OnMainThread
           from panel in DarkroomPanel.Interface.Show(doc, expand: true)
           from selected in panel.Session.Show(state => state with { Layout = state.Layout with { Tool = DarkroomInterface.Views } })
           select unit;

    private static IO<Unit> Controlled(RhinoDoc doc, RunAct act)
        => from settings in Settings
           from items in Stored(settings, static store => store.Run(Items()))
           from belongs in IO.lift(() => Belongs(doc)).OnMainThread
           let own = items.Filter(item => belongs(item.Data))
           let active = own.Filter(static item => item.Status is WorkStatus.Leased).Last
           from session in Current(doc, active)
           from action in act is RunAct.Stop
               ? (from cancelled in (active || own.Filter(static item => item.Status is WorkStatus.Ready).Last)
                      .Traverse(item => Release(settings, item.Id, new ReleaseAction.Cancel())).As()
                  from interrupted in active.Traverse(item => s_stops.ValueIO.Map(gates => gates.Find(item.Id)
                      .Iter(static stop => ignore(stop.TrySetResult(unit))))).As()
                  from stopped in session.Filter(_ => active.IsNone).Traverse(static held => held.Stop).As()
                  from cleared in After(None)
                  select unit)
               : (from item in IO.lift(active.ToFin(Fault.Of(DarkroomReason.Missing, act)))
                  from restart in s_restarts.ValueIO.Map(gates => gates.Find(item.Id))
                  from controlled in restart.Match(
                      Some: gate => act is RunAct.Continue ? IO.lift(() => ignore(gate.TrySetResult(unit))) : unitIO,
                      None: () => Toggled(item.Id, session, act is RunAct.Pause))
                  select unit)
           from changed in s_beats.SwapIO(static count => count + 1)
           select unit;

    private static IO<Option<RenderSession>> Current(RhinoDoc doc, Option<WorkItem<QueueJob, QueueProgress>> leased)
        => leased.Match(Some: item => s_executions.ValueIO.Bind(active => active.Find(item.Id)
                .Traverse(static row => RenderJob.Current(row.Document)).As().Map(static found => found.Flatten())),
            None: () => RenderJob.Current(doc));

    internal static IO<Option<RenderSession>> Capture(RhinoDoc doc)
        => from belongs in IO.lift(() => Belongs(doc)).OnMainThread
           from rendering in s_executions.ValueIO.Map(active => toSeq(active.Values).Find(row => belongs(row.Job)))
           from session in RenderJob.Current(rendering.Map(static row => row.Document).IfNone(doc))
           select session;

    private static IO<Unit> Toggled(WorkId id, Option<RenderSession> session, bool pause)
        => from current in session.Traverse(held => held.State.Map(state => (Session: held, State: state))).As()
           from toggled in pause ? current.Match(
               Some: row => row.State switch {
                   { Status: RenderStatus.Paused } => unitIO,
                   { Status: RenderStatus.Rendering, CanPause: true } => row.Session.SetPaused(paused: true),
                   { Status: RenderStatus.Rendering or RenderStatus.Initializing or RenderStatus.Waiting or RenderStatus.Quiescent } => Hold(id, Some(row.Session.Stop)),
                   _ => Hold(id, None),
               },
               None: () => Hold(id, None))
               : current.Filter(static row => row.State.Status is RenderStatus.Paused)
                   .Traverse(static row => row.Session.SetPaused(paused: false)).As().Map(unit)
           select toggled;

    private static IO<Unit> Hold(WorkId id, Option<IO<Unit>> stop)
        => (from gate in IO.lift(static () => new TaskCompletionSource<Unit>(TaskCreationOptions.RunContinuationsAsynchronously))
            from gates in s_restarts.SwapIO(current => current.TryAdd(id, gate))
            from stopped in stop.Filter(_ => gates.Find(id) == Some(gate))
                .Traverse(cancel => cancel | @catch(error => Withdrawn(id, gate) >> IO.fail<Unit>(error))).As()
            select unit).Uninterrupted;

    private static IO<Unit> Withdrawn(WorkId id, TaskCompletionSource<Unit> gate) => s_restarts.SwapIO(current => current.Find(id) == Some(gate) ? current.Remove(id) : current).Map(unit);

    private static IO<Unit> HeldAtTurn(WorkId id)
        => from gate in s_restarts.ValueIO.Map(gates => gates.Find(id))
           from waited in gate.Traverse(held => Session.Waited(held.Task.WaitAsync).Ensuring(Withdrawn(id, held))).As()
           select unit;

    private static IO<Unit> Released(WorkId id) => s_restarts.SwapIO(gates => gates.Remove(id)).Map(unit);

    private static IO<Unit> Retried(RhinoDoc doc, Guid id)
        => from reading in Read(doc)
           from work in IO.lift(reading.Work.ToFin(Fault.Of(DarkroomReason.Missing, id)))
           from prior in IO.lift(work.Checkpoint.ToFin(Fault.Of(DarkroomReason.Missing, id)))
           from skipped in IO.lift(reading.TakeOf(id).Filter(static take => take.SkippedAt.IsSome).ToFin(Fault.Of(DarkroomReason.Missing, id)))
           from started in work.Status switch {
               WorkStatus.Leased => Requested(reading.Settings, work.Id, id),
               WorkStatus.Completed => RenderQueue.Read(doc).Bind(current => Started(doc, current with { Entries = work.Data.Entries, Starts = None },
                   new QueueTarget.Here(), continuation: Some(prior with {
                       Batch = Reopened(work.Data, prior.Batch, [id]),
                       Rendering = Some(id),
                       Position = None,
                       FrameStarted = None,
                       DeliveringAt = None,
                       RetrySealed = false,
                   }))),
               _ => IO.fail<Unit>(Fault.Of(DarkroomReason.Missing, id)),
           }
           select started;

    private static IO<Unit> Requested(QueueSettings settings, WorkId batch, Guid entry)
        => from accepted in Stored(settings, store => store.Run(Operation.Transaction(scoped =>
               from current in scoped.Run(Items(new WorkFilter(Id: Some(batch))))
               from ready in IO.lift(Fault.Unless(current.Exists(item => item.Status is WorkStatus.Leased
                   && item.Checkpoint.Exists(progress => !progress.RetrySealed
                       && progress.Batch.Takes.At(item.Data.Entries.FindIndex(shot => shot.Id == entry)).Exists(static take => take.SkippedAt.IsSome))),
                   DarkroomReason.Busy, batch))
               let key = entry.ToString("N")
               from submitted in scoped.Run(Work.Enqueue(RetryQueue(batch), key, entry, DictionaryCodec.Info<Guid>(), 1, dedupe: Some(new Dedupe(key))))
               select unit)))
           from changed in s_beats.SwapIO(static count => count + 1)
           select unit;

    private static BatchProgress Reopened(QueueJob job, BatchProgress progress, HashSet<Guid> requested)
        => new(progress.Takes.Map((take, index) => take.SkippedAt.IsSome && requested.Contains(job.Entries[index].Id)
            ? take with { SkippedAt = None, Attempts = 0 } : take).Strict());

    private static IO<Unit> Started(RhinoDoc doc, RenderQueue queue, QueueTarget target, Option<QueueProgress> continuation = default)
        => from camera in CameraRows.Stop(doc)
           from settings in Settings
           from draft in QueueJob.Of(doc, queue).Bind(job => job.Graded(doc))
           let requested = draft with { DeliverOnComplete = target is QueueTarget.JobFile, Continuation = continuation, Target = Some(target), Failure = Some(settings.Failure) }
           from now in Clock
           from another in target is QueueTarget.Here or QueueTarget.OtherRhino { Quits: false }
               ? Stored(settings, store => store.Run(Items(new WorkFilter(Status: Some(WorkStatus.Leased)))))
                   .Bind(items => Other(items.Filter(item => item.Data.Document != draft.Document), settings, now))
               : IO.pure(Option<OtherRunSummary>.None)
           from plan in QueuePlan.Inspect(doc, requested, settings)
           from findings in QueueChecks.Find(plan, requested, target, settings, another.IsSome ? Seq(StandardCheck.RhinoIdle) : [])
           let missing = findings.Found.Filter(static finding => finding.Grade is CheckGrade.Refusal && finding.Asset.IsSome && finding.Job.IsSome)
           let omitted = toHashMap(missing.Choose(finding => finding.Job.Bind(index => requested.Entries.At(index))
                   .Map(entry => (entry.Id, finding.Reason.Message)))
               .GroupBy(static row => row.Id, static row => row.Message)
               .Select(static group => (group.Key, string.Join(Environment.NewLine, group.Distinct()))))
           let job = requested with {
               Omitted = omitted,
           }
           from accepted in IO.lift(continuation.IsSome || job.Entries.Count == omitted.Count
               ? findings.Accepted : new RenderFindings(findings.Found.Filter(finding => !missing.Exists(ignored => ignored == finding))).Accepted)
           from nonempty in IO.lift(() => Fault.Unless(!job.Entries.IsEmpty, DarkroomReason.NoActiveEntries, doc.Name)).OnMainThread
           from cautioned in IO.lift(() => Session.Logger.Iter(logger => findings.Found
               .Filter(static found => found.Grade is CheckGrade.Caution || found.Asset.IsSome)
               .Iter(found => Cautioned(logger, found.Reason.Message))))
           from ran in target switch {
               QueueTarget.Here => Submitted(doc, job, settings),
               QueueTarget.JobFile file => job.Packed(doc, file.Folder, file.Stem).Map(unit),
               QueueTarget.OtherRhino other => HandedOver(doc, job, other, settings),
           }
           select unit;

    // --- [PREVIEWS]

    private static IO<Unit> Previewed(RhinoDoc doc, QueuedRender draft)
        => from camera in CameraRows.Stop(doc)
           from settings in Settings
           from queue in RenderQueue.Read(doc)
           let entry = queue.Equivalent(draft).Map(existing => draft with { Id = existing.Id }).IfNone(draft)
           from view in DarkroomState.ViewOf(doc).Read
           let moves = entry.Series.Exists(static series => series.Moves)
           let moment = moves ? view.Head.Bind(static held => held.CameraFrame).Filter(held => held.Entry == entry.Id)
               .Map(held => int.Min(held.Frame, entry.Frames - 1)).IfNone(0) : 0
           from job in entry.JobFor(doc)
           from animated in moves ? entry.Camera(doc, moment).Map(Some) : IO.pure(Option<CameraView>.None)
           from previous in moves && moment > 0 ? entry.Camera(doc, moment - 1).Map(Some) : IO.pure(Option<CameraView>.None)
           let time = entry.Series.Map(series => NodaTime.Duration.FromSeconds(moment / series.Rate))
           let prepared = job with { Camera = animated || job.Camera, Time = time }
           from findings in RenderFindings.Of(new RenderPlan(doc, [prepared], []), Some(RenderCheck.Standard(settings.DiskReserve)))
           from accepted in IO.lift(findings.Accepted)
           from added in unless(queue.Entries.Exists(held => held.Id == entry.Id), RenderQueue.Of(doc).Write(new Rasm.UI.Editing.Commit<RenderQueue>(
               DarkroomWords.Write(LocalText.Culture, "Undo.View.Added", ("view", entry.Label)), current => current.Added(entry)))).As()
           let render = from stamp in DocumentEvents.Stamp(doc)
                        from kept in prepared.Run(doc, session => Kept(doc, entry, moment, time, previous, settings, stamp, session)
                            .Bind(_ => DarkroomState.Write(doc, view => view with { Entry = Some(entry.Id), Moment = moment })))
                        select unit
           from started in IO.lift(() => ignore(Session.StartAsync(render.Bracket().OnMainThread.Ensuring(s_beats.SwapIO(static count => count + 1).Map(unit)))))
           select unit;

    private static IO<Unit> Kept(RhinoDoc doc, QueuedRender entry, int moment, Option<NodaTime.Duration> time, Option<CameraView> previous,
        QueueSettings settings, DocumentStamp stamp, RenderSession session)
        => from stack in EffectList.State<DarkroomEffect, EffectChain>(doc)
           from looks in LookLibrary.Of(doc).Read
           from run in DarkroomEffect.Definition.Run(Some(doc), entry.Stack(looks.Head.IfNone(LookLibrary.Empty), stack))
           from camera in session.Camera
           from graded in use(GradedFrame.Open(run with { Time = time, PreviousCamera = previous }, session, camera))
           from saved in KeptFrames.Keep(entry.Id, moment, graded, settings.KeptSide, Some(stamp))
           select saved;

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
           from started in IO.lift(() => ignore(Session.StartAsync(Worked(item.Partition, settings))))
           select unit;

    // --- [RUNS]

    private static IO<Unit> Submitted(RhinoDoc doc, QueueJob job, QueueSettings settings)
        => from saved in job.Snapshot(doc)
           from partition in IO.lift(saved.Partition)
           from now in Clock
           from queued in Stored(settings, store => store.Run(Enqueued(saved, partition, settings, now)))
           from changed in s_beats.SwapIO(static count => count + 1)
           from started in queued switch {
               WriteOutcome<WorkId>.Created => IO.lift(() => ignore(Session.StartAsync(Worked(partition, settings)))),
               WriteOutcome<WorkId>.Deduplicated => saved.ReleaseSnapshot,
           }
           select unit;

    private static IO<Unit> Worked(string partition, QueueSettings settings) {
        IO<Unit> work = Stored(settings, store =>
            from worker in WorkerId.Current
            from leased in Monad.recur(unit, _ => Leasing(store, worker, partition, settings)).As()
            select unit);
        return After(None) >> (settings.KeepAwake ? MachinePower.Awake(nameof(Darkroom), work) : work);
    }

    private static IO<Next<Unit, Unit>> Leasing(Store store, WorkerId worker, string partition, QueueSettings settings)
        => store.Run(Operation.Transaction(scoped =>
                from live in scoped.Run(Items(new WorkFilter(Status: Some(WorkStatus.Leased))))
                from now in Clock
                from found in live.Exists(item => item.VisibleAt > now)
                    ? IO.pure(Seq<Lease<QueueJob, QueueProgress>>())
                    : scoped.Run(Work.Lease(Renders, worker, settings.Heartbeat.Silence, QueueJob.Codec, QueueProgress.Codec, partition: Some(partition)))
                select found))
            .Bind(found => found.Head.Match(
                Some: lease => Leased(store, lease, settings).Map(static _ => Next.Loop<Unit, Unit>(unit)),
                None: () => store.Run(Items(new WorkFilter(Status: Some(WorkStatus.Ready))))
                    .Bind(rows => rows.Exists(item => string.Equals(item.Partition, partition, StringComparison.Ordinal))
                        ? IO.yieldFor(settings.Heartbeat.Interval.ToTimeSpan()).Map(static _ => Next.Loop<Unit, Unit>(unit))
                        : IO.pure(Next.Done<Unit, Unit>(unit)))));

    private static IO<Unit> Leased(Store store, Lease<QueueJob, QueueProgress> lease, QueueSettings settings)
        => from started in Clock
           from held in atomIO((lease.Resume || lease.Data.Continuation).IfNone(() => new QueueProgress(started,
               new BatchProgress(lease.Data.Entries.Map(entry => new TakeProgress(None, [], None) {
                   PriorFailure = lease.Data.Omitted.Find(entry.Id),
                   SkippedAt = Conversions.Present(lease.Data.Omitted.ContainsKey(entry.Id), started),
               })))))
           from stop in IO.lift(static () => new TaskCompletionSource<Unit>(TaskCreationOptions.RunContinuationsAsynchronously))
           from outcome in (from registered in s_stops.SwapIO(gates => gates.AddOrUpdate(lease.Id, stop))
                            from render in Scopes.Forked(Executed(store, lease, settings, held, stop).Try())
                            from renewal in Scopes.Forked(Renewed(store, lease, settings).Map(static _ => Option<(string Filename, ReadOnlyMemory<byte> Picture)>.None).Try())
                            from cancelled in Scopes.Forked(Session.Waited(stop.Task.WaitAsync)
                                .Bind(static _ => IO.fail<Option<(string Filename, ReadOnlyMemory<byte> Picture)>>(Errors.Cancelled)).Try())
                            from first in awaitAny(render, renewal, cancelled)
                            select first).Bracket()
               .Ensuring(Released(lease.Id) >> s_stops.SwapIO(gates => gates.Remove(lease.Id)).Map(unit))
           from environment in IO.env
           from ended in outcome.Match(
               Fail: error => (environment.Token.IsCancellationRequested, error.Is(Errors.Cancelled), DataReason.Fenced.IsCauseOf(error)) switch {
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
               Succ: image => Succeeded(store, lease, settings, held, image))
           select ended;

    private static IO<Option<(string Filename, ReadOnlyMemory<byte> Picture)>> Executed(
        Store store, Lease<QueueJob, QueueProgress> lease, QueueSettings settings, Atom<QueueProgress> held, TaskCompletionSource<Unit> stop)
        => Opened(lease.Data).Use(doc => (from registered in Scopes.Acquired(
                s_executions.SwapIO(open => open.AddOrUpdate(lease.Id, (lease.Data, doc))).Map(_ => doc),
                _ => s_executions.SwapIO(open => open.Remove(lease.Id)).Map(unit))
            from closing in DocumentEvents.Closing.In(doc).Subscribe(_ => ignore(stop.TrySetResult(unit)))
            from ran in Ran(doc, store, lease, settings, held)
            from progress in held.ValueIO
            from image in CompletionImage(doc, lease.Data, progress, settings.Notices)
            select image).Bracket());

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
        => held.Value.DeliveringAt.IsSome ? lease.Data.Deliver(doc, held.Value) :
           from draft in QueuePlan.Inspect(doc, lease.Data, settings, frame => held.SwapIO(progress => progress.Kept(frame)).Map(unit)).OnMainThread
           from findings in QueueChecks.Find(draft, lease.Data with { Continuation = Some(held.Value) }, new QueueTarget.Here(), settings).OnMainThread
           from accepted in IO.lift(findings.Accepted)
           from plan in draft.Materialized(lease.Data.Entries)
           from completed in Progresses.Metered<Unit>(new ProgressScope.AllDocuments(), nameof(Darkroom), plan.Batch.Frames,
               meter => Batched(doc, store, lease, settings, held, plan, meter))
           select completed;

    private static IO<Unit> Batched(
        RhinoDoc doc, Store store, Lease<QueueJob, QueueProgress> lease, QueueSettings settings, Atom<QueueProgress> held, QueuePlan plan, WorkProgress<Unit> meter) {
        Func<BatchEvent, IO<Unit>> report = Reported(store, lease, held, meter);
        IO<BatchProgress> Run(RenderBatch batch)
            => Monad.recur(unit, _ => held.ValueIO
                .Bind(progress => batch.Run(doc, report, Some(progress.Batch)).OnMainThread)
                .Map(static progress => Next.Done<Unit, BatchProgress>(progress))
                | @catch(error => error.Is(Errors.Cancelled) && s_restarts.Value.ContainsKey(lease.Id), _ =>
                    HeldAtTurn(lease.Id).Map(static _ => Next.Loop<Unit, BatchProgress>(unit)))).As();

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
                   from drained in Drained(store, lease, held)
                   select drained.RetrySealed ? Next.Done<Unit, BatchProgress>(drained.Batch) : Next.Loop<Unit, BatchProgress>(unit)).As()
               from delivered in when(lease.Data.HasSidecars,
                   from now in Clock
                   from delivering in Save(store, lease, held, was => was with { DeliveringAt = Some(now) })
                   from result in lease.Data.Deliver(doc, delivering)
                   select result).As()
               select unit;
    }

    private static IO<QueueProgress> Drained(Store store, Lease<QueueJob, QueueProgress> lease, Atom<QueueProgress> held)
        => (from previous in held.ValueIO
            from drained in store.Run(Operation.Transaction(scoped =>
                from requests in scoped.Run(RetryRequests(lease.Id))
                let progress = previous with {
                    Batch = Reopened(lease.Data, previous.Batch, toHashSet(requests.Map(static row => row.Data))),
                    Rendering = None, Position = None, FrameStarted = None, RetrySealed = requests.IsEmpty,
                }
                from persisted in scoped.Run(lease.Checkpoint(progress))
                from accepted in IO.lift(Renewal(persisted))
                from consumed in requests.MapM(request => scoped.Run(Work.Release(RetryQueue(lease.Id), request.Id, new ReleaseAction.Cancel())))
                select progress))
            from stored in held.SwapIO(_ => drained)
            from beat in s_beats.SwapIO(static count => count + 1)
            select stored).Uninterrupted;

    private static Func<BatchEvent, IO<Unit>> Reported(Store store, Lease<QueueJob, QueueProgress> lease, Atom<QueueProgress> held, WorkProgress<Unit> meter) {
        TakeProgress Complete(TakeProgress take, int index) => take.FinishedAt.IsSome && take.Frames.Count < lease.Data.Entries[index].Frames ? take with { FinishedAt = None, Attempts = 0 } : take;

        IO<Unit> Checkpoint(Func<QueueProgress, QueueProgress> change)
            => from progress in Save(store, lease, held, change)
               from reported in IO.lift(() => meter.Report((progress.Batch.Completed, progress.Rendering
                   .Bind(id => lease.Data.Entries.Find(entry => entry.Id == id))
                   .Map(entry => DarkroomWords.Write(LocalText.Culture, "Run.StatusBar", ("owner", nameof(Darkroom)), ("view", entry.Label)))
                   .IfNone(nameof(Darkroom)))))
               select unit;

        return happened => happened switch {
            BatchEvent.Rendering start => from released in HeldAtTurn(lease.Id)
                from now in Clock
                from written in Checkpoint(was => was with { Rendering = Some(lease.Data.Entries[start.Take].Id), Position = start.Moment.Number, FrameStarted = Some(now) })
                select written,
            BatchEvent.Deferred => unitIO,
            BatchEvent.Skipped { Take: var take, Reason: var reason } => IO.lift(() => Session.Logger.Iter(logger => Skipped(logger, take, reason.Message))),
            BatchEvent.Saved { Take: var take, Moment: var moment, Timing: var timing } =>
                from usage in ProcessUsage.Read().Try()
                let peak = usage.ToOption().Bind(static sample => sample.Footprint.Map(static memory => memory.PeakBytes) || sample.PeakResidentBytes)
                from progress in peak.Match(Some: bytes => held.SwapIO(was => was with { Peak = long.Max(was.Peak, bytes) }), None: () => held.ValueIO)
                from logged in IO.lift(() => Session.Logger.Filter(static logger => logger.IsEnabled(LogLevel.Information)).Iter(logger =>
                    Rendered(logger, take, moment.Number.Map(static number => number.To()).ToNullable(), timing.Setup, timing.Render, timing.Save,
                        progress.Peak, progress.Batch.Completed)))
                select unit,
            BatchEvent.Progressed advanced => Checkpoint(was => was with {
                Batch = new BatchProgress(advanced.Progress.Takes.Map(Complete).Strict()),
                FrameStarted = was.Rendering.Bind(id => lease.Data.Entries.FindIndex(entry => entry.Id == id) is >= 0 and var index
                    ? advanced.Progress.Takes.At(index) : None).Exists(take => take.Last == (was.Position || Some(SequenceNumber.MinValue)))
                    ? None : was.FrameStarted,
            }),
        };
    }

    private static IO<QueueProgress> Save(Store store, Lease<QueueJob, QueueProgress> lease, Atom<QueueProgress> held,
        Func<QueueProgress, QueueProgress> change)
        => (from previous in held.ValueIO
            let progress = change(previous)
            from outcome in Updated(store, lease.Checkpoint(progress))
            from accepted in IO.lift(Renewal(outcome))
            from stored in held.SwapIO(_ => progress)
            from beat in s_beats.SwapIO(static count => count + 1)
            select stored).Uninterrupted;

    private static IO<Unit> Renewed(Store store, Lease<QueueJob, QueueProgress> lease, QueueSettings settings)
        => (from waited in IO.yieldFor(settings.Heartbeat.Interval.ToTimeSpan())
            from outcome in Updated(store, lease.Renew(settings.Heartbeat.Silence))
            from renewed in IO.lift(Renewal(outcome))
            select unit).Repeat();

    // --- [ENDINGS]

    private static IO<Unit> Succeeded(Store store, Lease<QueueJob, QueueProgress> lease, QueueSettings settings, Atom<QueueProgress> held,
        Option<(string Filename, ReadOnlyMemory<byte> Picture)> image)
        => from finished in Finished(store, lease, new WorkOutcome.Complete())
           from released in lease.Data.ReleaseSnapshot | @catch(static error => !error.Is(Errors.Cancelled), static error => IO.lift(() => Session.Failed(error)))
           from progress in held.ValueIO
           from now in Clock
           let rows = lease.Data.Entries.Zip(progress.Batch.Takes).Strict()
           let ready = rows.Filter(static row => row.Second.Frames.Count == row.First.Frames && row.Second.SkippedAt.IsNone)
           let skipped = rows.Choose(static row => row.Second.Skipped.Map(reason => (Entry: row.First.Label, Reason: reason)))
           let retried = ready.Choose(static row => row.Second.PriorFailure.Map(reason => (Entry: row.First.Label, Reason: reason))).Head
           from pending in store.Run(Items())
           let after = settings.After.Filter(_ => !pending.Exists(static item => item.Status is WorkStatus.Leased or WorkStatus.Ready))
           from origin in IO.lift(() => Origin(lease.Data)).OnMainThread
           from told in NoticeSender.Default.Notify(settings.Notices,
               new QueueNotice.Complete(ready.Count, rows.Count, progress.Batch.Completed, now - progress.Started, skipped, retried, image),
               after.Map(static _ => (Caption: DarkroomWords.Write(LocalText.Culture, "Picture.Cancel"), Run: After(None)))
                   || origin.Map(doc => (Caption: DarkroomWords.Write(LocalText.Culture, "Morning.Review"), Run: ViewRows.Review(doc))), origin)
           from queued in store.Run(Items())
           from powered in after.Filter(_ => !queued.Exists(static item => item.Status is WorkStatus.Leased or WorkStatus.Ready))
               .Traverse(static power => power.Run.Fork().Bind(static fork => After(Some(fork)))).As()
           select unit;

    private static IO<Option<(string Filename, ReadOnlyMemory<byte> Picture)>> CompletionImage(RhinoDoc doc, QueueJob job, QueueProgress progress, NoticeSettings settings)
        => job.Entries.Zip(progress.Batch.Takes)
            .Find(static row => row.Second.Frames.Count == row.First.Frames && row.Second.SkippedAt.IsNone)
            .Filter(_ => settings.Phone && settings.Topic.IsSome).Match(
                Some: row => (from looks in LookLibrary.Of(doc).Read
                              from stack in EffectList.State<DarkroomEffect, EffectChain>(doc)
                              from grade in IO.lift(job.Grade(row.First, looks.Head.IfNone(LookLibrary.Empty), stack))
                              from picture in KeptFrames.PhonePicture(doc, row.First, grade)
                              select picture).OnMainThread
                    | @catch(static error => !error.Is(Errors.Cancelled), static error => IO.lift(() => Session.Failed(error)).Map(Option<(string, ReadOnlyMemory<byte>)>.None)),
                None: static () => IO.pure(Option<(string, ReadOnlyMemory<byte>)>.None));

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
           let work =
               from exited in parent.Traverse(Exited).As()
               from partition in IO.lift(job.Partition)
               from now in Clock
               from queued in Stored(settings, store => store.Run(Enqueued(job, partition, settings, now)))
               from worked in Worked(partition, settings)
               from quit in when(keyed.IsSome, RhinoProcess.Quit.OnMainThread).As()
               select unit
           from started in IO.lift(() => ignore(keyed.IsSome
               ? ProcessEnvironment.WithInherited(Session.Activities.Map(static source => source.Name).ToOption(), inherited => Session.StartAsync(
                   work, nameof(Job), inherited.TraceId != default ? Some(new TraceLink(inherited, ActivityKind.Consumer)) : None))
               : Session.StartAsync(work, nameof(Job))))
           select unit;

    private static IO<Unit> Offering
        => from settings in Settings
           from now in Clock
           from worker in WorkerId.Current
           from found in Stored(settings, store =>
               from items in store.Run(Items())
               from reclaimed in items.Filter(item => item.Status is WorkStatus.Leased
                       && item.Owner.Exists(owner => string.Equals(owner.Host, worker.Host, StringComparison.OrdinalIgnoreCase)))
                   .MapM(item => item.Owner.Traverse(static owner => owner.IsLocalAlive()).As()
                       .Bind(alive => when(!alive.Exists(static current => current),
                           store.Run(Work.Release(Renders, item.Id, new ReleaseAction.Reclaim(None))).Map(unit)).As()))
               from current in store.Run(Items())
               select current)
           let latest = found.AsEnumerable().GroupBy(static item => item.Partition, StringComparer.Ordinal)
               .ToFrozenDictionary(static partition => partition.Key, static partition => partition.Max(static item => item.UpdatedAt), StringComparer.Ordinal)
           from posted in found.Filter(static item => item.Status is WorkStatus.Ready or WorkStatus.DeadLettered || (item.Status is WorkStatus.Cancelled && item.Checkpoint.IsSome))
               .Filter(item => latest[item.Partition] == item.UpdatedAt)
               .MapM(item => NoticeSender.Default.Notify(settings.Notices with { Here = true, Phone = false },
                   Stopped(item.Data, item.Checkpoint.IfNone(() => new QueueProgress(now, new BatchProgress([])))),
                   Some((Caption: DarkroomWords.Write(LocalText.Culture, "Run.Resume"), Run: Resumed(item, settings)))))
           select unit;

    // --- [STORE]

    private static IO<T> Stored<T>(QueueSettings settings, Func<Store, IO<T>> body)
        => IO.lift(static () => Session.PlugIn.Bind(static plugIn => FilePath.From(Path.Join(Directory.CreateDirectory(plugIn.SettingsDirectory).FullName, "queue.db"))))
            .Bind(path => new SqliteAddress(Path: Some(path), BusyTimeout: Some(settings.Heartbeat.Interval / 2)).Use(Clock, body));

    private static Operation<WriteOutcome<WorkId>> Enqueued(QueueJob job, string partition, QueueSettings settings, Instant now)
        => Work.Enqueue(Renders, partition, job, QueueJob.Codec, settings.Retries + 1, job.Priority,
            Delay(job.Starts, now),
            Some(new Dedupe(partition)));

    internal static Option<NodaTime.Duration> Delay(Option<LocalTime> at, Instant now)
        => at.Bind(time => {
            DateTimeZone zone = DarkroomPlugIn.Zone;
            LocalDate date = now.InZone(zone).Date;
            return Seq(date.At(time), date.PlusDays(1).At(time)).Bind(local => zone.MapLocal(local) switch {
                { Count: 0 } => Seq(zone.AtLeniently(local).ToInstant()),
                { Count: 2 } duplicate => Seq(duplicate.First().ToInstant(), duplicate.Last().ToInstant()),
                var unique => Seq(unique.First().ToInstant()),
            }).Find(start => start > now).Map(start => start - now);
        });

    private static IO<Unit> After(Option<ForkIO<Unit>> next) => s_after.Exchange(_ => next).Bind(static prior => prior.Traverse(static fork => fork.Cancel).As()).Map(static _ => unit);

    private static DocumentSource Opened(QueueJob job)
        => job.Model.Match<DocumentSource>(
            Some: model => new DocumentSource.Window(model) { Close = job.OwnedSnapshot && OperatingSystem.IsMacOS() },
            None: () => new DocumentSource.Keyed(job.Document));

    private static Option<RhinoDoc> Origin(QueueJob job)
        => job.Origin.Bind(static path => Optional(RhinoDoc.FromFilePath(path.To())))
            || Optional(RhinoDoc.FromRuntimeSerialNumber(job.Document)).Filter(doc => Belongs(doc)(job))
            || job.Model.Bind(static path => Optional(RhinoDoc.FromFilePath(path.To())));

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

    [LoggerMessage(LogLevel.Information, "render queue take {Take} frame {Frame}: setup {Setup}, render {Render}, save {Save}, peak process memory {Peak} bytes, {Completed} frames saved")]
    private static partial void Rendered(ILogger logger, int take, int? frame, NodaTime.Duration setup,
        NodaTime.Duration render, NodaTime.Duration save, long peak, long completed);
}
