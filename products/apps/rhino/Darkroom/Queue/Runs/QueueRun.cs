using System.Diagnostics;
using Darkroom.Cameras;
using Darkroom.Queue.Planning;
using NodaTime;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Queues;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.Skia.Panels;
using Rasm.Storage.Files;
using Rasm.Telemetry;
using Rasm.Traversals;
using Rhino;

namespace Darkroom.Queue.Runs;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record RunAct {
    internal sealed record RenderView(QueuedRender Entry) : RunAct;

    internal sealed record Repair(QueuedRender Entry, KeptGeneration Source, RenderRegion.Share Region) : RunAct;

    internal sealed record Use(KeptGeneration Frame) : RunAct;

    internal sealed record Start(QueueTarget Target) : RunAct;

    internal sealed record RenderFolder : RunAct;

    internal sealed record Pause : RunAct;

    internal sealed record Resume : RunAct;

    internal sealed record Stop : RunAct;

    internal sealed record Retry(Guid Entry) : RunAct;

    internal sealed record MoveToFront(Guid Entry) : RunAct;

    internal sealed record Cancel(Guid Entry) : RunAct;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class QueueRun {
    private const string FolderVariable = "RENDER_QUEUE";

    // --- [READS]

    public static ReadModel<RunReading> Reading { get; } = new(QueueInspection.Changed, static doc => Read(doc, review: true)) {
        AllDocuments = ViewRendering.Changed + RenderJob.Changed
            + KeptFrames.Changed.Signal()
            + HostEvent.Of(PlugInSettings.Stored.State.Changed)
            + RenderingEvent.Events.Of<RenderingEvent.EngineStateChanged>().Signal(),
    };

    private static IO<RunReading> Read(RhinoDoc doc, bool review = false)
        => from settings in QueueSettings.Read
           from views in ViewList.Read(doc)
           from queue in settings.Queue
           from found in queue.Read(ViewRendering.Program).Try().runFin.As()
           let reading = found.IfFail(static _ => new QueueReading([]))
           from belongs in ViewRendering.Belonging(doc)
           let own = ViewRun.Of(reading, ViewRendering.Program).Filter(run => run.Jobs.Exists(job => belongs(job.Job))).Strict()
           let work = own.Find(static run => run.Active.IsSome) || own.Find(static run => !run.Ended) || own.Last
           from working in ViewRendering.Working(queue.Folder)
           from local in Local(belongs)
           from session in Drawing(doc, local)
           from state in session.Traverse(static held => held.State).As()
           from other in Other(reading, belongs, views.Priority)
           from visible in QueueInspection.Visible(doc)
           from planned in !review || !visible || session.IsSome || work.Exists(static run => !run.Ended)
               ? IO.pure((Findings: new RenderFindings([]), RequiredBytes: 0L))
               : ViewSet.Of(doc, views).Bind(set => QueueInspection.Measure(doc, set, views.Target, settings, other.IsSome))
           from chosen in work.ToSeq().Bind(static run => run.Jobs).MapM(static job =>
               KeptFrames.Chosen(job.Job.Id, job.Entry.Id).Map(frames => (job.Entry.Id, frames)))
           let active = views.Entries.Filter(static entry => entry.Active).Strict()
           let current = new RunReading(work, new RenderFindings(planned.Findings.Found + found.Match(Succ: static _ => Seq<RenderFinding>(),
                   Fail: error => [new RenderFinding(CheckGrade.Refusal, Fault.Of(FinishingReason.QueueFolder, queue.Folder, inner: error))])), active.Map(static entry => entry.Id).Strict()) {
               Settings = settings,
               Working = working,
               CanControlRenderer = local.IsSome,
               CurrentRender = state,
               Other = other,
               Chosen = toHashMap(chosen),
               PlannedFrames = active.Sum(static entry => (long)entry.Frames),
               PlannedBytes = planned.RequiredBytes,
           }
           from index in KeptFrames.ReadIndex((views.Entries + current.Entries).Map(static entry => entry.Id).Distinct().Strict(), current.Committed)
           select current with { Kept = index.Kept, RunPrints = index.RunPrints };

    private static IO<Option<OtherRun>> Other(QueueReading reading, Func<QueuedJob, bool> belongs, int priority)
        => reading.Jobs.Find(job => job.State is JobState.Rendering && !belongs(job)).Traverse(job =>
            from origin in ViewRendering.Origin(job)
            from open in IO.lift(() => origin.Map(static doc => (Serial: doc.RuntimeSerialNumber, doc.Name))).OnMainThread
            let jobs = reading.Submitted(job.Submission)
            select new OtherRun(open.Map(static doc => doc.Serial),
                (open.Map(static doc => doc.Name) || job.Source.Map(static path => Path.GetFileName(path.To()))).IfNone(job.Program),
                job.Title, ViewRendering.Program.Read(job).ToOption().Map(static held => held.Work.Entry),
                jobs.Sum(static held => (long)held.Saved), jobs.Sum(static held => (long)held.Frames),
                reading.Jobs.Filter(held => !held.Ended && !belongs(held) && held.Priority >= priority).Traverse(static held => held.Finishes).As()
                    .Bind(static times => times.Fold(Option<Instant>.None, static (last, at) => Some(last.Map(held => Instant.Max(held, at)).IfNone(at)))))).As();

    private static IO<Option<QueuedJob>> Local(Func<QueuedJob, bool> belongs)
        => RenderWorker.Running.Map(running => running.Find(job => ViewRendering.Program.Wrote(job) && belongs(job)));

    private static IO<Option<RenderSession>> Drawing(RhinoDoc doc, Option<QueuedJob> local)
        => local.Match(Some: static job => IO.pure(job.State is JobState.Rendering rendering ? rendering.Session : None), None: () => RenderJob.Current(doc));

    internal static IO<Option<RenderSession>> Capture(RhinoDoc doc)
        => ViewRendering.Belonging(doc).Bind(Local).Bind(local => Drawing(doc, local));

    // --- [ACTS]

    public static IO<Unit> Act(RhinoDoc doc, RunAct act)
        => act switch {
            RunAct.RenderView view => RenderPreview.Render(doc, view.Entry),
            RunAct.Repair repair => Shown(doc, repair.Source).Bind(job => RenderPreview.Repair(doc, repair.Entry, repair.Source, repair.Region, job)),
            RunAct.Use use => Shown(doc, use.Frame).Bind(job => RenderPreview.Use(doc, use.Frame, job)),
            RunAct.Start start => ViewList.Read(doc).Bind(views => Started(doc, views, start.Target)),
            RunAct.RenderFolder => Handed(doc),
            RunAct.Pause => Own(doc).Bind(static held => Controlled(held.Local, SessionControl.Pause)),
            RunAct.Resume => Own(doc).Bind(static held => held.Local.Exists(static job => job.State is JobState.Waiting) || held.Run.CurrentRender.Exists(static state => state.Status is RenderStatus.Paused)
                ? Controlled(held.Local, SessionControl.Resume)
                : IO.lift(held.Run.Work.Filter(_ => held.Run.CanResume).ToFin(Fault.Of(FinishingReason.Missing, nameof(RunAct.Resume)))).Bind(ViewRendering.Resume)),
            RunAct.Stop => Stopped(doc),
            RunAct.Retry retry => Retried(doc, retry.Entry),
            RunAct.MoveToFront front => Waiting(doc, front.Entry).Bind(static held => held.Queue.MoveToFront(held.Job.Id).Bind(Released(held.Job))),
            RunAct.Cancel cancel => Waiting(doc, cancel.Entry).Bind(static held => Cancelled(held.Queue, held.Job)) >> ViewRendering.Signal,
        };

    private static IO<(RunReading Run, Option<QueuedJob> Local)> Own(RhinoDoc doc)
        => from reading in Read(doc)
           from belongs in ViewRendering.Belonging(doc)
           from local in Local(belongs)
           select (reading, local);

    private static IO<(RenderQueue Queue, QueuedJob Job)> Waiting(RhinoDoc doc, Guid entry)
        => from reading in Read(doc)
           from job in IO.lift(reading.JobOf(entry).ToFin(Fault.Of(FinishingReason.Missing, entry)))
           from queue in reading.Settings.Queue
           select (queue, job.Job);

    private static IO<Option<Guid>> Shown(RhinoDoc doc, KeptGeneration frame)
        => Read(doc).Map(reading => reading.JobOf(frame.Entry).Filter(job => job.Completed.Exists(number => number == frame.Moment))
            .Map(static job => job.Job.Id));

    private static IO<Unit> Controlled(Option<QueuedJob> local, SessionControl control)
        => from job in IO.lift(local.ToFin(Fault.Of(RhinoReason.Unsupported, control)))
           from controlled in RenderWorker.Control(job.Id, control).Bind(Released(job))
           select unit;

    private static Func<bool, IO<Unit>> Released(QueuedJob job) => done => IO.lift(Fault.Unless(done, FinishingReason.Busy, job.Title)) >> ViewRendering.Signal;

    private static IO<Unit> Cancelled(RenderQueue queue, QueuedJob job)
        => queue.Cancel(job.Id) >> RenderWorker.Control(job.Id, SessionControl.Stop).Map(unit);

    private static IO<Unit> Stopped(RhinoDoc doc)
        => from reading in Read(doc)
           from queue in reading.Settings.Queue
           from cancelled in toSeq(reading.Work.ToSeq().Bind(static run => run.Jobs).Filter(static job => !job.Job.Ended).OrderBy(static job => job.Active)).IterM(job => Cancelled(queue, job.Job))
           from stopped in when(reading.Work.ForAll(static run => run.Ended), RenderJob.Current(doc)
               .Bind(static found => found.Traverse(static held => held.Control(SessionControl.Stop)).As().Map(unit))).As()
           from cleared in ViewRendering.After(None)
           from told in ViewRendering.Signal
           select unit;

    public static IO<Unit> ActivateOther(uint documentSerial)
        => from doc in IO.lift(() => Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(documentSerial), subject: documentSerial)).OnMainThread
           from focused in IO.lift(() => RhinoApp.SetFocusToMainWindow(doc)).OnMainThread
           from panel in FinishingPanel.Interface.Show(doc, expand: true)
           from selected in panel.Arrange(static layout => layout with { Tool = PanelInterface.Views })
           select unit;

    private static IO<Unit> Retried(RhinoDoc doc, Guid entry)
        => from reading in Read(doc)
           from run in IO.lift(reading.Work.Filter(_ => reading.CanRetry(entry)).ToFin(Fault.Of(FinishingReason.Missing, entry)))
           from job in IO.lift(run.Find(entry).ToFin(Fault.Of(FinishingReason.Missing, entry)))
           from views in ViewList.Read(doc)
           from started in job.Unfinished ? ViewRendering.Resume(run with { Jobs = [job] })
               : Started(doc, views with { Entries = [views.Entries.Find(held => held.Id == entry).IfNone(job.Entry) with { Active = true }], Starts = None }, new QueueTarget.Here(), Some(run.Id))
           select unit;

    // --- [STARTS]

    private static IO<Unit> Started(RhinoDoc doc, ViewList views, QueueTarget target, Option<Guid> run = default)
        => from camera in CameraNavigation.Stop(doc)
           from settings in QueueSettings.Read
           from draft in ViewSet.Of(doc, views)
           from placed in IO.lift(target is QueueTarget.JobFile ? draft.Output.Folder.Of(draft.Document).Map(folder => draft.Output with { Folder = new OutputFolder.Absolute(folder) }) : draft.Output)
           let set = draft with { Output = placed, Delivers = target is QueueTarget.JobFile }
           from shared in settings.Queue
           from running in RenderWorker.Running
           let busy = target is not QueueTarget.OtherRhino { Quits: true } && !running.IsEmpty
           from plan in QueuePlan.Inspect(doc, set, settings)
           from findings in QueueChecks.Find(plan, set, target, settings, busy ? Seq(RenderCheck.RhinoIdle) : [])
           let refused = QueueChecks.Refused(findings.Found)
           let ready = plan.Without(refused)
           from accepted in IO.lift(ready.Entries.IsEmpty ? findings.Accepted : QueueChecks.Global(findings).Accepted)
           from nonempty in IO.lift(() => Fault.Unless(!ready.Entries.IsEmpty, FinishingReason.NoActiveEntries, doc.Name)).OnMainThread
           from cautioned in IO.lift(() => Session.Logger.Iter(logger => findings.Found.Iter(found => Cautioned(logger, found.Reason.Message))))
           let id = run.IfNone(static () => Guid.CreateVersion7())
           from weighed in ready.Entries.MapM(row => ready.Extent(row).Map(size => (Work: row.Work(id, set), Weight: (double)size.Width * size.Height)))
           from now in IO.lift(static () => DarkroomPlugIn.Now)
           let submitted = fun((RenderQueue queue) => ViewRendering.Submit(doc, queue, weighed, views.Priority, Delay(views.Starts, now)).Uninterrupted)
           from ran in target switch {
               QueueTarget.Here => submitted(shared) >> ViewRendering.Start(shared.Folder),
               QueueTarget.JobFile file => Packed(doc, set, file, submitted),
               QueueTarget.OtherRhino other => HandedOver(shared, other, submitted(shared)),
           }
           select unit;

    private static IO<Unit> Packed(RhinoDoc doc, ViewSet set, QueueTarget.JobFile file, Func<RenderQueue, IO<Unit>> submitted)
        => from folder in IO.lift(file.Folder.Of(set.Document))
           from sent in submitted(RenderQueue.In(folder))
           let text = Wording.Write(LocalText.Culture, "Queue.FolderSaved", ("folder", folder.To()))
           from logged in Notice.Tell(text)
           from panel in FinishingPanel.Interface.Show(doc)
           from told in panel.Session.Tell(new Toast(text) {
               Action = Some((Wording.Write(LocalText.Culture, "Files.ShowInFinder"), IO.lift(FilePath.From(folder.To())).Bind(static path => FileViewer.Reveal([path])))),
           })
           select unit;

    private static IO<Unit> HandedOver(RenderQueue queue, QueueTarget.OtherRhino other, IO<Unit> submitted)
        => from saved in when(other.Quits, QueueChecks.Saved).As()
           from sent in submitted
           from key in IO.lift(Variable(FolderVariable))
           from opened in RhinoProcess.Open(new RhinoStart {
               Hidden = true,
               BatchMode = true,
               Script = Some(Macro.Of(QueueCommands.Queue, MacroStep.Word(nameof(RunAct.RenderFolder)))),
               Environment = [(key, queue.Folder.To())],
           })
           from quit in when(other.Quits, RhinoProcess.Quit.OnMainThread).As()
           select unit;

    // --- [FOLDERS]

    public static IO<Unit> Follow => ViewRendering.Follow >> IO.lift(static () => ignore(Session.StartAsync(Offered)));

    private static IO<Unit> Handed(RhinoDoc doc)
        => from key in IO.lift(Variable(FolderVariable))
           from keyed in IO.lift(() => Conversions.Present(Environment.GetEnvironmentVariable(key)))
           from folder in keyed.Match(
               Some: static held => IO.lift(FolderPath.From(held)),
               None: () => Prompt.Of(Wording.Write(LocalText.Culture, "Queue.FolderPrompt"), new ValueRequest<string>(new Domain<string>.File(new FileRules(FileChoice.Folder))))
                   .Ask(doc).Bind(static entered => IO.lift(FolderPath.From(entered.Value))))
           from started in keyed.IsNone ? ViewRendering.Start(folder)
               : IO.lift(() => ignore(ProcessEnvironment.WithInherited(Session.Activities.Map(static source => source.Name).ToOption(), inherited => Session.StartAsync(
                   ViewRendering.Rendered(folder).Ensuring(RhinoProcess.Quit.OnMainThread), nameof(Handed),
                   inherited.TraceId != default ? Some(new TraceLink(inherited, ActivityKind.Consumer)) : None))))
           select unit;

    private static IO<Unit> Offered
        => from settings in QueueSettings.Read
           from queue in settings.Queue
           from folder in IO.lift(() => Directory.Exists(queue.Folder.To()))
           from reading in folder ? queue.Read(ViewRendering.Program) : IO.pure(new QueueReading([]))
           from left in ViewRun.Of(reading, ViewRendering.Program).Filter(static run => !run.Ended).ChooseM(static run => Attended(run).Map(attended => Conversions.Present(!attended, run)))
           from told in left.IterM(run => NoticeSender.Notify(settings.Notices with { Here = true, Phone = false }, QueueNotice.Stopped.Of(run),
               Some((Caption: Wording.Write(LocalText.Culture, "Run.Resume"), Run: ViewRendering.Resume(run)))))
           select unit;

    private static IO<bool> Attended(ViewRun run)
        => run.Jobs.Choose(static job => job.Job.State is JobState.Rendering { By: var worker } ? Some(worker) : None)
            .MapM(static worker => string.Equals(worker.Host, Environment.MachineName, StringComparison.OrdinalIgnoreCase) ? worker.IsLocalAlive() : IO.pure(value: true))
            .Map(static alive => alive.Exists(identity));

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

    private static Fin<string> Variable(string name) => Session.Activities.Map(activities => TraceEnvironment.Key(Some(activities.Name), name));

    [LoggerMessage(Level = LogLevel.Warning, Message = "render queue caution: {Caution}")]
    private static partial void Cautioned(ILogger logger, string caution);
}
