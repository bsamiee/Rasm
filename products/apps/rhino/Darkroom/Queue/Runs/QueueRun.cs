using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.Skia.Editing.Properties;
using Darkroom.Interface.Cameras;
using System.Diagnostics;
using Darkroom.Interface;
using Darkroom.Queue.Frames;
using Darkroom.Queue.Planning;
using NodaTime;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;
using Rasm.Telemetry;
using Rasm.Traversals;
using Rhino;

namespace Darkroom.Queue.Runs;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record RunAct {
    internal sealed record Now(QueuedRender Entry) : RunAct;

    internal sealed record Patch(QueuedRender Entry, KeptGeneration Source, RenderRegion.Share Region) : RunAct;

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

    private const string JobVariable = "RENDER_JOB";

    private static IO<QueueSettings> Settings => DarkroomSettings.Stored.Read.Map(static settings => settings.Queue);

    private static IO<Instant> Clock => IO.lift(static () => DarkroomPlugIn.Now);

    // --- [READS]

    public static ReadModel<RunReading> Reading { get; } = new(QueueInspection.Changed, static doc => Read(doc, review: true)) {
        AllDocuments = QueueStore.Changed + RenderJob.Changed
            + KeptFrames.Changed.Signal()
            + HostEvent.Of(DarkroomSettings.Stored.State.Changed)
            + RenderingEvent.Events.Of<RenderingEvent.EngineStateChanged>().Signal(),
    };

    private static IO<RunReading> Read(RhinoDoc doc, bool review = false)
        => from settings in Settings
           from queue in RenderQueue.Read(doc)
           from items in QueueStore.Catalog(settings)
           from now in Clock
           from belongs in IO.lift(() => QueueJob.Belongs(doc)).OnMainThread
           let groups = items.Partition(item => belongs(item.Data))
           let own = groups.First
           let work = own.Filter(static item => item.Status is WorkStatus.Leased).Last
               || own.Filter(static item => item.Status is WorkStatus.Ready).Last || own.Last
           from alive in work.Filter(static item => item.Status is WorkStatus.Leased).Traverse(item => Alive(item, settings, now)).As()
           from waiting in work.Filter(static item => item.Status is WorkStatus.Ready).Bind(static item => item.Data.Parent).Traverse(QueueWorker.Alive).As()
           from other in Other(groups.Second, settings, now)
           from local in QueueWorker.Active(work.Map(static item => item.Id))
           from session in Current(doc, work.Filter(static item => item.Status is WorkStatus.Leased), local)
           from state in session.Traverse(static held => held.State).As()
           let busy = alive.Exists(static current => current)
           from visible in QueueInspection.Visible(doc)
           from planned in !review || !visible || busy || session.IsSome || work.Exists(static row => row.Status is WorkStatus.Ready)
               ? IO.pure((Findings: new RenderFindings([]), RequiredBytes: 0L))
               : QueueJob.Of(doc, queue).Bind(job => QueueInspection.Measure(doc, job, queue.Target, settings, other.IsSome))
           from retries in work.Filter(item => busy && item.Checkpoint.ForAll(static progress => !progress.RetrySealed))
               .Traverse(item => QueueStore.Use(settings, store => store.Run(QueueStore.RetryRequests(item.Id)))
                   .Map(static pending => toHashSet(pending.Map(static request => request.Data)))).As()
           let entries = (queue.Entries + work.Map(static row => row.Data.Entries).IfNone([])).Map(static entry => entry.Id).Distinct().Strict()
           let active = queue.Entries.Filter(static entry => entry.Active).Strict()
           from index in KeptFrames.ReadIndex(entries, work.Bind(static row => row.Checkpoint.Map(progress => progress.Committed(row.Data.Entries))).IfNone([]))
           select new RunReading(work, busy, work.Bind(item => item.Checkpoint.Map(progress => QueueEstimate.Of(item.Data, progress, now))),
               planned.Findings, active.Map(static entry => entry.Id).Strict()) {
               Retrying = retries,
               PlannedFrames = active.Sum(static entry => (long)entry.Frames),
               PlannedBytes = planned.RequiredBytes,
               Kept = index.Kept,
               RunPrints = index.RunPrints,
               Settings = settings,
               OtherDocument = other,
               Paused = state.Exists(static held => held.Status is RenderStatus.Paused) || local.Exists(static held => held.Paused),
               CanPause = state.Exists(static held => held.CanPause),
               CurrentRender = state,
               WaitingForParent = waiting.IfNone(noneValue: false),
           };

    private static IO<Option<OtherRunSummary>> Other(Seq<WorkItem<QueueJob, QueueProgress>> items, QueueSettings settings, Instant now)
        => items.Filter(static item => item.Status is WorkStatus.Leased).MapM(item =>
            from alive in Alive(item, settings, now)
            from open in alive ? IO.lift(() => item.Data.OpenOrigin().Map(doc => (doc.RuntimeSerialNumber, doc.Name))).OnMainThread
                : IO.pure(Option<(uint RuntimeSerialNumber, string Name)>.None)
            from local in QueueWorker.Active(Some(item.Id))
            from session in local.Traverse(static row => row.Current).As()
            from render in session.Flatten().Traverse(static held => held.State).As()
            let progress = item.Checkpoint.IfNone(() => new QueueProgress(now, new BatchProgress([])))
            let activeView = progress.Rendering.Bind(id => item.Data.Entries.Find(entry => entry.Id == id)) || item.Data.Entries.Head
            let name = open.Map(static doc => doc.Name) || (item.Data.Origin || item.Data.Model).Map(static model => Path.GetFileName(model.To()))
            let estimate = QueueEstimate.Of(item.Data, progress, now)
            let canPredict = local.Exists(static execution => execution.Open && !execution.Paused)
                && !render.Exists(static state => state.Status is RenderStatus.Paused) && progress.DeliveringAt.IsNone
            select activeView.Filter(_ => alive).Map(active => new OtherRunSummary(open.Map(static doc => doc.RuntimeSerialNumber),
                name.IfNone(() => DarkroomWords.Write(LocalText.Culture, "Night.OtherRhino")), active, estimate.Completed, estimate.Total,
                estimate.Prediction.Filter(_ => canPredict).Map(static prediction => prediction.Finish))))
            .Map(static rows => rows.Somes().Head);

    private static IO<bool> Alive(WorkItem<QueueJob, QueueProgress> item, QueueSettings settings, Instant now)
        => item.Owner
            .Filter(_ => item.HeartbeatAt.Exists(beat => now - beat < settings.Heartbeat.Silence))
            .Traverse(QueueWorker.Alive)
            .As()
            .Map(static alive => alive.IfNone(noneValue: false));

    // --- [ACTS]

    public static IO<Unit> Act(RhinoDoc doc, RunAct act) {
        return act switch {
            RunAct.Now now => RenderPreview.Render(doc, now.Entry),
            RunAct.Patch patch => RenderPreview.Repair(doc, patch.Entry, patch.Source, patch.Region),
            RunAct.Start start => RenderQueue.Read(doc).Bind(queue => Started(doc, queue, start.Target)),
            RunAct.Resume => Read(doc).Bind(reading => IO.lift(reading.Work.Filter(_ => reading.CanResume)
                .ToFin(Fault.Of(DarkroomReason.Missing, act))).Bind(item => QueueWorker.Resume(item.Id, item.Partition, reading.Settings))),
            RunAct.Retry retry => Retried(doc, retry.Entry),
            RunAct.Pause or RunAct.Continue or RunAct.Stop => Controlled(),
        };

        IO<Unit> Controlled()
            => from settings in Settings
               from items in QueueStore.Use(settings, static store => store.Run(QueueStore.Items(new WorkFilter(Statuses: [WorkStatus.Leased, WorkStatus.Ready]))))
               from belongs in IO.lift(() => QueueJob.Belongs(doc)).OnMainThread
               let own = items.Filter(item => belongs(item.Data))
               let active = own.Filter(static item => item.Status is WorkStatus.Leased).Last
               from local in QueueWorker.Active(active.Map(static item => item.Id))
               from action in act is RunAct.Stop
                   ? (from cancelled in (active || own.Filter(static item => item.Status is WorkStatus.Ready).Last)
                          .Traverse(item => QueueStore.Release(settings, item.Id, new ReleaseAction.Cancel())).As()
                      from interrupted in local.Traverse(static held => held.Stop).As()
                      from stopped in when(active.IsNone, RenderJob.Current(doc).Bind(static found =>
                          found.Traverse(static held => held.Stop).As().Map(unit))).As()
                      from cleared in QueueWorker.After(None)
                      select unit)
                   : (from runner in IO.lift(local.ToFin(Fault.Of(RhinoReason.Unsupported, act)))
                      from controlled in runner.Toggle(act is RunAct.Pause)
                      select unit)
               from changed in QueueStore.Signal
               select unit;
    }

    public static IO<Unit> ActivateOther(uint documentSerial)
        => from doc in IO.lift(() => Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(documentSerial), subject: documentSerial)).OnMainThread
           from focused in IO.lift(() => RhinoApp.SetFocusToMainWindow(doc)).OnMainThread
           from panel in DarkroomPanel.Interface.Show(doc, expand: true)
           from selected in panel.Session.Show(state => state with { Layout = state.Layout with { Tool = DarkroomInterface.Views } })
           select unit;

    private static IO<Option<RenderSession>> Current(RhinoDoc doc, Option<WorkItem<QueueJob, QueueProgress>> leased, Option<QueueWorker> local)
        => leased.IsNone ? RenderJob.Current(doc) : local.Map(static runner => runner.Current).IfNone(static () => IO.pure(Option<RenderSession>.None));

    internal static IO<Option<RenderSession>> Capture(RhinoDoc doc)
        => IO.lift(() => QueueJob.Belongs(doc)).OnMainThread.Bind(belongs => QueueWorker.Capture(doc, belongs));

    private static IO<Unit> Retried(RhinoDoc doc, Guid id)
        => from reading in Read(doc)
           from work in IO.lift(reading.Work.Filter(_ => reading.CanRetry(id)).ToFin(Fault.Of(DarkroomReason.Missing, id)))
           from prior in IO.lift(work.Checkpoint.ToFin(Fault.Of(DarkroomReason.Missing, id)))
           from started in work.Status switch {
               WorkStatus.Leased => Requested(reading.Settings, work.Id, id),
               WorkStatus.Completed or WorkStatus.Cancelled or WorkStatus.DeadLettered =>
                   from entry in IO.lift(work.Data.Entries.Find(shot => shot.Id == id).ToFin(Fault.Of(DarkroomReason.Missing, id)))
                   from current in RenderQueue.Read(doc)
                   let remaining = work.Status is WorkStatus.Completed
                   let edited = current.Entries.Find(held => held.Id == id).IfNone(entry) with { Active = true }
                   let originals = remaining ? work.Data.Entries.Map(held => held.Id == id ? edited : held) : Seq(edited)
                   let continued = remaining ? Some(prior with {
                       Batch = new BatchProgress(prior.Batch.Takes.Map(held => held.Take == id && held.Pending.IsNone
                           ? new TakeProgress(id) { PriorFailure = held.PriorFailure } : held).Strict()),
                       Generations = prior.Generations.Remove(id),
                       Grades = [],
                       Rendering = None,
                       Position = None,
                       FrameStarted = None,
                       DeliveringAt = None,
                       RetrySealed = false,
                   }) : None
                   from retried in Started(doc, current with { Entries = originals, Starts = None }, new QueueTarget.Here(),
                       continuation: continued, grades: remaining ? work.Data.GradesAt(work.Checkpoint).Remove(id) : [])
                   select unit,
               _ => IO.fail<Unit>(Fault.Of(DarkroomReason.Missing, id)),
           }
           select started;

    private static IO<Unit> Requested(QueueSettings settings, WorkId batch, Guid entry)
        => from accepted in QueueStore.Use(settings, store => store.Run(Operation.Transaction(scoped =>
               from current in scoped.Run(QueueStore.Items(new WorkFilter(Id: Some(batch))))
               from ready in IO.lift(Fault.Unless(current.Exists(item => item.Status is WorkStatus.Leased
                   && item.Checkpoint.Exists(progress => !progress.RetrySealed
                       && progress.Take(entry).Exists(static take => take.SkippedAt.IsSome))),
                   DarkroomReason.Busy, batch))
               let key = entry.ToString("N")
               from submitted in scoped.Run(Work.Enqueue(QueueStore.RetryQueue(batch), key, entry, DictionaryCodec.Info<Guid>(), 1, dedupe: Some(new Dedupe(key))))
               select unit)))
           from changed in QueueStore.Signal
           select unit;

    private static IO<Unit> Started(RhinoDoc doc, RenderQueue queue, QueueTarget target, Option<QueueProgress> continuation = default,
        HashMap<Guid, EncodedBytes> grades = default)
        => from camera in CameraNavigation.Stop(doc)
           from settings in Settings
           from draft in QueueJob.Of(doc, queue)
           let requested = draft with { DeliverOnComplete = target is QueueTarget.JobFile, Continuation = continuation, Target = Some(target), Failure = Some(settings.Failure), Grades = grades }
           from now in Clock
           from belongs in IO.lift(() => QueueJob.Belongs(doc)).OnMainThread
           from another in target is QueueTarget.Here or QueueTarget.OtherRhino { Quits: false }
               ? QueueStore.Use(settings, static store => store.Run(QueueStore.Items(new WorkFilter(Statuses: [WorkStatus.Leased]))))
                   .Bind(items => Other(items.Filter(item => !belongs(item.Data)), settings, now))
               : IO.pure(Option<OtherRunSummary>.None)
           from plan in QueuePlan.Inspect(doc, requested, settings)
           from findings in QueueChecks.Find(plan, requested, target, settings, another.IsSome ? Seq(StandardCheck.RhinoIdle) : [])
           let refused = QueueChecks.Reasons(findings)
           let runnable = plan.Entries.Exists(row => !refused.ContainsKey(row.Index))
           let job = requested with {
               Omitted = toHashMap(requested.Entries.Map((entry, index) => refused.Find(index).Map(reason => (entry.Id, reason))).Somes()),
               Grades = grades + toHashMap(plan.Entries.Map(static row => (row.Entry.Id, row.FrozenGrade))),
           }
           from accepted in IO.lift(runnable ? QueueChecks.Global(findings).Accepted : findings.Accepted)
           from nonempty in IO.lift(() => Fault.Unless(!job.Entries.IsEmpty, DarkroomReason.NoActiveEntries, doc.Name)).OnMainThread
           from cautioned in IO.lift(() => Session.Logger.Iter(logger => findings.Found.Iter(found => Cautioned(logger, found.Reason.Message))))
           from ran in target switch {
               QueueTarget.Here => Submitted(doc, job, settings),
               QueueTarget.JobFile file => Packed(doc, job, file),
               QueueTarget.OtherRhino other => HandedOver(doc, job, other, settings),
           }
           select unit;

    private static IO<Unit> Packed(RhinoDoc doc, QueueJob job, QueueTarget.JobFile file)
        => from packed in job.Packed(doc, file.Folder, file.Stem)
           let text = DarkroomWords.Write(LocalText.Culture, "Queue.FileSaved", ("file", packed.File.To()))
           from logged in IO.lift(() => RhinoApp.WriteLine(text)).OnMainThread
           from panel in DarkroomPanel.Interface.Show(doc)
           from told in panel.Session.Tell(new Rasm.Skia.Interfaces.Toast(text) {
               Action = Some((DarkroomWords.Write(LocalText.Culture, "Files.ShowInFinder"), FileViewer.Reveal([packed.File]))),
           })
           select unit;

    private static IO<Unit> HandedOver(RhinoDoc doc, QueueJob job, QueueTarget.OtherRhino other, QueueSettings settings)
        => from saved in when(other.Quits, QueueChecks.Saved).As()
           from parent in other.Quits ? WorkerId.Current.Map(Some) : IO.pure(Option<WorkerId>.None)
           from packed in (job with { Parent = parent }).Packed(doc, other.Folder, other.Stem)
           from queued in QueueStore.Submit(packed.Job, settings)
           from key in IO.lift(Variable(JobVariable))
           from opened in RhinoProcess.Open(new RhinoStart {
               Hidden = true,
               BatchMode = true,
               Script = Some(Macro.Of(QueueCommands.RenderJob)),
               Environment = toHashMap(Seq((Key: key, Value: packed.File.To()))),
           })
           from quit in when(other.Quits, RhinoProcess.Quit.OnMainThread).As()
           select unit;

    // --- [RUNS]

    private static IO<Unit> Submitted(RhinoDoc doc, QueueJob job, QueueSettings settings)
        => from saved in job.Snapshot(doc)
           from submitted in QueueStore.Submit(saved, settings)
               .Ensuring(result => result.Match(Succ: submitted => submitted.Outcome is WriteOutcome<WorkId>.Created ? unitIO : saved.ReleaseSnapshot,
                   Fail: _ => QueueStore.Use(settings, store => store.Run(QueueStore.Items(new WorkFilter(
                           Partition: saved.Partition.ToOption(),
                           Statuses: [WorkStatus.Ready, WorkStatus.Leased]))))
                       .Bind(items => when(!items.Exists(item => item.Data.Model == saved.Model), saved.ReleaseSnapshot).As())))
               .Bind(submitted => when(submitted.Outcome is WriteOutcome<WorkId>.Created,
                   IO.lift(() => ignore(Session.StartAsync(QueueWorker.Start(submitted.Partition, settings))))).As()
                   >> QueueStore.Signal).Uninterrupted
           select unit;

    // --- [JOBS]

    public static IO<Unit> Offered => QueueStore.Watch >> IO.lift(static () => ignore(Session.StartAsync(
        QueueStore.Location.Bind(static file => when(File.Exists(file.To()), Offering).As()))));

    public static IO<Unit> Job(CommandRun run)
        => from key in IO.lift(Variable(JobVariable))
           from keyed in IO.lift(() => Conversions.Present(Environment.GetEnvironmentVariable(key)))
           from path in keyed.Match(
               Some: static held => IO.lift(FilePath.From(held)),
               None: () => Prompt.Of(DarkroomWords.Write(LocalText.Culture, "Queue.JobFilePrompt"),
                   new ValueRequest<string>(new Domain<string>.File(new FileRules(FileChoice.Open) { Kinds = [(nameof(QueueJob), Seq(".json"))] })))
                   .Ask(run.Document)
                   .Bind(static entered => IO.lift(FilePath.From(entered.Value))))
           from job in QueueJob.Read(path)
           from settings in Settings
           let work =
               from queued in QueueStore.Submit(job, settings)
               from worked in QueueWorker.Start(queued.Partition, settings)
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
           from found in QueueStore.Use<Seq<WorkItem<QueueJob, QueueProgress>>>(settings, store =>
               from leased in store.Run(QueueStore.Summaries(new WorkFilter(Statuses: [WorkStatus.Leased])))
               from reclaimed in leased.Filter(item => item.Owner.Exists(owner => string.Equals(owner.Host, worker.Host, StringComparison.OrdinalIgnoreCase)))
                   .MapM(item => item.Owner.Traverse(static owner => owner.IsLocalAlive()).As()
                       .Bind(alive => when(!alive.Exists(static current => current),
                           store.Run(Work.Release(QueueStore.Name, item.Id, new ReleaseAction.Reclaim(None))).Map(unit)).As()))
               from all in store.Run(QueueStore.Summaries())
               let latest = all.AsEnumerable().GroupBy(static item => item.Partition, StringComparer.Ordinal)
                   .ToFrozenDictionary(static partition => partition.Key, static partition => partition.Max(static item => item.UpdatedAt), StringComparer.Ordinal)
               let resumable = all.Filter(static item => item.Status is WorkStatus.Ready or WorkStatus.DeadLettered || (item.Status is WorkStatus.Cancelled && item.HasCheckpoint))
                   .Filter(item => latest[item.Partition] == item.UpdatedAt)
               from current in resumable.MapM(item => store.Run(QueueStore.Items(new WorkFilter(Id: Some(item.Id))))).Map(static rows => rows.Flatten().Strict())
               select current)
           from posted in found.MapM(item => NoticeSender.Default.Notify(settings.Notices with { Here = true, Phone = false },
               QueueNotice.Stopped.Of(item.Data, item.Checkpoint.IfNone(() => new QueueProgress(now, new BatchProgress([])))),
               Some((Caption: DarkroomWords.Write(LocalText.Culture, "Run.Resume"), Run: QueueWorker.Resume(item.Id, item.Partition, settings)))))
           select unit;

    // --- [SCHEDULING]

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

    private static Fin<string> Variable(string name) => Session.Activities.Map(activities => ProcessEnvironment.Key(Some(activities.Name), name));

    // --- [LOGS]

    [LoggerMessage(Level = LogLevel.Warning, Message = "render queue caution: {Caution}")]
    private static partial void Cautioned(ILogger logger, string caution);

}
