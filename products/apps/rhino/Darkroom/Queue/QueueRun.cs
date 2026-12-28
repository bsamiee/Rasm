using System.ComponentModel;
using System.Diagnostics;
using Darkroom.Cameras;
using NodaTime;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.Panels;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.PlugIns.Commands;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.RhinoCommon.PlugIns.Notices;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Queues;
using Rasm.Skia.Panels;
using Rasm.Storage.Files;
using Rasm.Telemetry;
using Rasm.Traversals;
using Rhino;

namespace Darkroom.Queue;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class QueueRun {
    private const string FolderVariable = "RENDER_QUEUE";

    // --- [READS]

    public static ReadModel<RunReading> Reading { get; } = new(QueueInspection.Changed, static doc => Read(doc, review: true)) {
        AllDocuments = ViewRendering.Changed + RenderJob.Changed
            + KeptFrames.Changed.Signal()
            + HostEvent.Of(PlugInSettings.Stored.State.Changed)
            + RenderEvents.EngineBusy.Signal(),
    };

    private static IO<RunReading> Read(RhinoDoc doc, bool review = false)
        => from settings in QueueSettings.Read
           from views in ViewList.Read(doc)
           from queue in settings.Queue
           from found in queue.Read(ViewRendering.Program).Try().runFin.As()
           let jobs = found.IfFail(static _ => Seq<QueuedJob>())
           let own = ViewRun.Of(jobs).Filter(run => run.Jobs.Exists(job => Queued(doc, job.Job))).Strict()
           let work = own.Find(static run => run.Active.IsSome) || own.Find(static run => !run.Ended) || own.Last
           from working in RenderWorker.Working(queue.Folder)
           from local in Local(doc)
           from session in Drawing(doc, local)
           from state in session.Traverse(static held => held.State).As()
           from other in IO.lift(() => Other(jobs, doc, views.Priority)).OnMainThread
           from visible in QueueInspection.Visible(doc)
           from planned in !review || !visible || session.IsSome || work.Exists(static run => !run.Ended)
               ? IO.pure((Findings: Seq<RenderFinding>(), RequiredBytes: 0L))
               : ViewSet.Of(doc, views).Bind(set => QueueInspection.Measure(doc, set, views.Target, settings, other.IsSome))
           from chosen in work.ToSeq().Bind(static run => run.Jobs).MapM(static job =>
               KeptFrames.Chosen(job.Job.Id, job.Entry.Id).Map(frames => (job.Entry.Id, frames)))
           let active = views.Entries.Filter(static entry => entry.Active).Strict()
           let current = new RunReading(work, planned.Findings + found.Match(Succ: static _ => Seq<RenderFinding>(),
                   Fail: error => [new RenderFinding(Fault.Of(FinishingReason.QueueFolder, queue.Folder, inner: error), Refuses: true)]), active.Map(static entry => entry.Id).Strict()) {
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

    private static bool Queued(RhinoDoc doc, QueuedJob job) => job.Origin.Exists(origin => origin.RuntimeSerialNumber == doc.RuntimeSerialNumber);

    private static Option<OtherRun> Other(Seq<QueuedJob> jobs, RhinoDoc doc, int priority)
        => jobs.Find(job => job.State is JobState.Rendering { Silent.IsNone: true } && !Queued(doc, job)).Map(job => {
            Seq<QueuedJob> run = jobs.Filter(held => held.Submission == job.Submission).Strict();
            return new OtherRun(job.Origin.Map(static open => open.RuntimeSerialNumber),
                (job.Origin.Map(static open => open.Name) || job.Source.Map(static path => Path.GetFileName(path.To()))).IfNone(job.Program),
                job.Title, ViewRendering.Program.Read(job).ToOption().Map(static held => held.Work.Entry),
                run.Sum(static held => (long)held.Saved), run.Sum(static held => (long)held.Frames),
                jobs.Filter(held => !held.Ended && !Queued(doc, held) && held.Priority >= priority).Traverse(static held => held.Finishes).As().Bind(ViewRun.Latest));
        });

    private static IO<Option<QueuedJob>> Local(RhinoDoc doc)
        => RenderWorker.Running.Map(running => running.Find(job => ViewRendering.Program.Wrote(job) && Queued(doc, job)));

    private static IO<Option<RenderSession>> Drawing(RhinoDoc doc, Option<QueuedJob> local)
        => local.Match(Some: static job => IO.pure(job.State is JobState.Rendering rendering ? rendering.Session : None), None: () => RenderJob.Current(doc));

    internal static IO<Option<RenderSession>> Capture(RhinoDoc doc) => Local(doc).Bind(local => Drawing(doc, local));

    // --- [ACTS]

    internal static IO<Unit> Repair(RhinoDoc doc, QueuedRender entry, KeptGeneration source, RenderRegion.Share region)
        => Shown(doc, source).Bind(job => RenderPreview.Repair(doc, entry, source, region, job));

    internal static IO<Unit> Use(RhinoDoc doc, KeptGeneration frame) => Shown(doc, frame).Bind(job => RenderPreview.Use(doc, frame, job));

    [Description("Makes the render before the newest one the view's own. Once more brings back the one it replaced")]
    internal static IO<Unit> UseEarlier(RhinoDoc doc, Guid entry)
        => KeptFrames.Pair(entry, 0).Bind(pair => IO.lift(pair.Previous.ToFin(Fault.Of(FinishingReason.NoEarlierRender, entry)))).Bind(kept => Use(doc, kept));

    private static IO<Option<Guid>> Shown(RhinoDoc doc, KeptGeneration frame)
        => Read(doc).Map(reading => reading.JobOf(frame.Entry).Filter(job => job.Completed.Exists(number => number == frame.Moment))
            .Map(static job => job.Job.Id));

    internal static IO<Unit> Pause(RhinoDoc doc) => Local(doc).Bind(static local => Controlled(local, SessionControl.Pause));

    internal static IO<Unit> Resume(RhinoDoc doc)
        => from reading in Read(doc)
           from local in Local(doc)
           from resumed in local.IsSome && reading.Paused ? Controlled(local, SessionControl.Resume)
               : IO.lift(reading.Work.Filter(_ => reading.CanResume).ToFin(Fault.Of(FinishingReason.Missing, nameof(Resume)))).Bind(ViewRendering.Resume)
           select unit;

    private static IO<Unit> Controlled(Option<QueuedJob> local, SessionControl control)
        => from job in IO.lift(local.ToFin(Fault.Of(RhinoReason.Unsupported, control)))
           from controlled in RenderWorker.Control(job.Id, control).Bind(Released(job))
           select unit;

    private static Func<bool, IO<Unit>> Released(QueuedJob job) => done => IO.lift(Fault.Unless(done, FinishingReason.Busy, job.Title)) >> ViewRendering.Signal;

    internal static IO<Unit> MoveToFront(RhinoDoc doc, Guid entry) => Waiting(doc, entry).Bind(static held => held.Queue.MoveToFront(held.Job.Id).Bind(Released(held.Job)));

    internal static IO<Unit> Cancel(RhinoDoc doc, Guid entry) => Waiting(doc, entry).Bind(static held => held.Queue.Cancel(held.Job.Id).Map(unit)) >> ViewRendering.Signal;

    private static IO<(RenderQueue Queue, QueuedJob Job)> Waiting(RhinoDoc doc, Guid entry)
        => from reading in Read(doc)
           from job in IO.lift(reading.JobOf(entry).ToFin(Fault.Of(FinishingReason.Missing, entry)))
           from queue in reading.Settings.Queue
           select (queue, job.Job);

    internal static IO<Unit> Stop(RhinoDoc doc)
        => from reading in Read(doc)
           from queue in reading.Settings.Queue
           from cancelled in toSeq(reading.Work.ToSeq().Bind(static run => run.Jobs).Filter(static job => !job.Job.Ended).OrderBy(static job => job.Active)).IterM(job => queue.Cancel(job.Job.Id).Map(unit))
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

    [Description("Renders views again that failed or lost their pictures. One goes on from the frame it stopped at while its settings, the model and the place of its files are as they were, and else starts over")]
    internal static IO<Unit> Retry(RhinoDoc doc, params Seq<Guid> entries)
        => from reading in Read(doc)
           from run in IO.lift(reading.Work.Filter(_ => entries.Exists(reading.CanRetry)).ToFin(Fault.Of(FinishingReason.Missing, entries)))
           from views in ViewList.Read(doc).Map(static held => held with { Starts = None, Target = new QueueTarget.Here() })
           from set in Stated(doc, views)
           from model in DocumentStamp.Of(doc)
           let asked = run.Jobs.Filter(job => entries.Exists(id => id == job.Entry.Id) && reading.CanRetry(job.Entry.Id))
               .Map(job => (Job: job, Entry: views.Entries.Find(held => held.Id == job.Entry.Id).IfNone(job.Entry)))
               .Partition(row => row.Job.Unfinished && row.Job.Renders(row.Entry) && row.Job.Renders(model, set.Output))
           from resumed in unless(asked.First.IsEmpty, ViewRendering.Resume(run with { Jobs = asked.First.Map(static row => row.Job).Strict() })).As()
           from started in unless(asked.Second.IsEmpty, Started(doc, views with {
               Entries = asked.Second.Map(static row => row.Entry with { Active = true }).Strict(),
           }, Some(run.Id))).As()
           select unit;

    // --- [STARTS]

    internal static IO<Unit> Start(RhinoDoc doc, QueueTarget target) => ViewList.Read(doc).Bind(views => Started(doc, views with { Target = target }));

    private static IO<Unit> Started(RhinoDoc doc, ViewList views, Option<Guid> run = default)
        => from camera in CameraNavigation.Stop(doc)
           from settings in QueueSettings.Read
           from set in Stated(doc, views)
           from shared in settings.Queue
           from running in RenderWorker.Running
           let busy = views.Target is not QueueTarget.OtherRhino { Quits: true } && !running.IsEmpty
           from plan in QueuePlan.Inspect(doc, set, settings)
           from findings in QueueChecks.Find(plan, set, views.Target, settings, busy ? Seq(RenderCheck.RhinoIdle) : [])
           let refused = QueueChecks.Refused(findings)
           from accepted in IO.lift((plan.Without(refused).Entries.IsEmpty ? findings : QueueChecks.Global(findings)).Accepted)
           from cautioned in IO.lift(() => Session.Logger.Iter(logger => findings.Iter(found => Cautioned(logger, found.Reason.Message))))
           from works in plan.Works(run.IfNone(static () => Guid.CreateVersion7()), set, refused)
           from now in IO.lift(static () => DarkroomPlugIn.Now)
           let submitted = fun((RenderQueue queue) => ViewRendering.Submit(doc, queue, works, views.Priority, Delay(views.Starts, now)).Uninterrupted)
           from ran in views.Target switch {
               QueueTarget.Here => submitted(shared) >> ViewRendering.Start(shared.Folder),
               QueueTarget.JobFile file => Packed(doc, set, file, submitted),
               QueueTarget.OtherRhino other => HandedOver(shared, other, submitted(shared)),
           }
           select unit;

    [Description("The views as they are queued, with their files in one folder whichever Mac writes them")]
    private static IO<ViewSet> Stated(RhinoDoc doc, ViewList views)
        => from set in ViewSet.Of(doc, views)
           from folder in IO.lift(!set.Output.Delivers ? set.Output.Folder : set.Output.Folder.Of(set.Document).Map<OutputFolder>(static held => new OutputFolder.Absolute(held)))
           select set with { Output = set.Output with { Folder = folder } };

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
               Script = Some(Macro.Of(QueueCommands.Queue, MacroStep.Word(nameof(RenderFolder)))),
               Environment = [(key, queue.Folder.To())],
           })
           from quit in when(other.Quits, RhinoProcess.Quit.OnMainThread).As()
           select unit;

    // --- [FOLDERS]

    public static IO<Unit> Follow => ViewRendering.Follow >> IO.lift(static () => ignore(Session.StartAsync(Offered)));

    [Description("The folder another Rhino started this one to render. It renders that one alone, then quits")]
    internal static IO<Option<FolderPath>> Assigned
        => IO.lift(static () => Variable(FolderVariable).ToOption().Bind(static key => Conversions.Present(Environment.GetEnvironmentVariable(key))).Traverse(FolderPath.From).As());

    internal static IO<Unit> RenderFolder(RhinoDoc doc)
        => from assigned in Assigned
           from folder in assigned.Match(
               Some: IO.pure,
               None: () => Prompt.Of(Wording.Write(LocalText.Culture, "Queue.FolderPrompt"), new ValueRequest<string>(new Domain<string>.File(new FileRules(FileChoice.Folder))))
                   .Ask(doc).Bind(static entered => IO.lift(FolderPath.From(entered))))
           from started in assigned.IsNone ? ViewRendering.Start(folder)
               : IO.lift(() => ignore(ProcessEnvironment.WithInherited(Session.Activities.Map(static source => source.Name).ToOption(), inherited => Session.StartAsync(
                   ViewRendering.Rendered(folder).Ensuring(RhinoProcess.Quit.OnMainThread), nameof(RenderFolder),
                   inherited.TraceId != default ? Some(new TraceLink(inherited, ActivityKind.Consumer)) : None))))
           select unit;

    private static IO<Unit> Offered
        => from settings in QueueSettings.Read
           from queue in settings.Queue
           from folder in IO.lift(() => Directory.Exists(queue.Folder.To()))
           from jobs in folder ? queue.Read(ViewRendering.Program) : IO.pure(Seq<QueuedJob>())
           from left in ViewRun.Of(jobs).Filter(static run => !run.Ended).ChooseM(static run => Attended(run).Map(attended => Conversions.Present(!attended, run)))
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
