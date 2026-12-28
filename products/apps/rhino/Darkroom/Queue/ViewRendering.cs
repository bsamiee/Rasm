using System.ComponentModel;
using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Output.Delivery;
using NodaTime;
using Rasm.Processes;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.Panels;
using Rasm.RhinoCommon.PlugIns.Notices;
using Rasm.RhinoCommon.Render.Queues;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;

namespace Darkroom.Queue;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ViewJob(QueuedJob Job, ViewWork Work, HashMap<int, KeptGeneration> Frames) {
    internal QueuedRender Entry => Work.Entry;

    internal Seq<SequenceNumber> Completed => Job.Rendered.Map(static frame => frame.Number);

    [Description("The Macs that rendered its frames, with how many each of them made")]
    internal Seq<(string Host, int Frames)> Makers => toSeq(Job.Rendered.CountBy(static frame => frame.By.Host, StringComparer.OrdinalIgnoreCase).Select(static row => (row.Key, row.Value))).Strict();

    internal Option<string> LeftOut => Job.State is JobState.Failed failed ? Some(failed.Reason) : None;

    internal HashMap<int, Seq<string>> Omissions { get; init; }

    [Description("What its saved frames lack, each reason once with the number of frames it holds for")]
    internal Option<string> Omitted
        => Conversions.Present(string.Join(" · ", toSeq(Omissions.Values).Bind(static reasons => reasons).CountBy(static reason => reason, StringComparer.Ordinal)
            .Select(static row => Wording.Write(LocalText.Culture, "Run.Omitted", ("count", row.Value), ("reason", row.Key)))));

    internal bool Active => Job.State is JobState.Rendering { Silent.IsNone: true };

    internal bool Delivering => Active && Job.Saved >= Job.Frames;

    internal bool Deferred => Job.State is JobState.Waiting && Job.Failure.IsSome;

    internal bool Unfinished => Job.State is JobState.Failed or JobState.Cancelled;

    [Description("Whether it renders the view as it is set now, apart from its name")]
    internal bool Renders(QueuedRender entry) => (Entry.RenderIdentity() with { Name = entry.Name, Active = entry.Active }) == entry.RenderIdentity();

    [Description("Whether the model is as it was when the view was queued, and the files it writes as it renders go where they went")]
    internal bool Renders(DocumentStamp model, OutputCapture output)
        => Work.Grade.IsSome && (Work with { Output = Work.Output.Delivers || output.Delivers ? output : Work.Output }).Key(model).Exists(key => Job.Key == Some(key));

    internal Option<Instant> EndedAt
        => Job.State switch {
            JobState.Finished finished => Some(finished.At),
            JobState.Failed failed => Some(failed.At),
            JobState.Cancelled cancelled => Some(cancelled.At),
            JobState.Rendering or JobState.Waiting => None,
        };

    internal Option<Instant> FinishedAt => Job.State is JobState.Finished finished ? Some(finished.At) : None;

    internal HashMap<int, KeptGeneration> Committed
        => toHashMap(Completed.Choose(number => Frames.Find(number.To()).Map(frame => (number.To(), frame))));

    // --- [TIMES]

    internal Option<NodaTime.Duration> Measured => Some(Job.Spent).Filter(static spent => spent > NodaTime.Duration.Zero);

    internal Option<NodaTime.Duration> Time
        => Job.Left.Map(left => Job.Spent + left) || Measured.Map(spent => Job.Saved >= Job.Frames ? spent : spent / Job.Saved * Job.Frames);
}

internal sealed record ViewRun(Guid Id, Seq<ViewJob> Jobs) {
    internal Seq<QueuedRender> Entries => Jobs.Map(static job => job.Entry);

    internal bool Ended => Jobs.ForAll(static job => job.Job.Ended);

    internal bool Finished => Ended && !Jobs.Exists(static job => job.Job.State is JobState.Cancelled);

    internal Option<ViewJob> Active => Jobs.Find(static job => job.Active);

    internal Option<Instant> Started => Jobs.Choose(static job => job.Job.Started).Fold(Option<Instant>.None, static (first, at) => Some(first.Map(held => Instant.Min(held, at)).IfNone(at)));

    internal Option<Instant> EndedAt => Ended ? Latest(Jobs.Choose(static job => job.EndedAt)) : None;

    internal Option<Instant> Finishes
        => Jobs.Filter(static job => !job.Job.Ended).Traverse(static job => job.Job.Finishes).As().Bind(Latest);

    internal Option<ViewJob> Find(Guid entry) => Jobs.Find(job => job.Entry.Id == entry);

    internal static Option<Instant> Latest(Seq<Instant> times) => times.Fold(Option<Instant>.None, static (last, at) => Some(last.Map(held => Instant.Max(held, at)).IfNone(at)));

    internal static Seq<ViewRun> Of(Seq<QueuedJob> jobs)
        => toSeq(jobs.Choose(static job => ViewRendering.Program.Read(job).ToOption().Map(held => new ViewJob(job,
                held.Work with { Grade = held.Work.Grade || held.Kept.Bind(static kept => kept.Grade) }, held.Kept.Map(static kept => kept.Frames).IfNone([])) { Omissions = held.Kept.Map(static kept => kept.Omissions).IfNone([]) }))
            .OrderBy(static job => job.Job.Id).GroupBy(static job => job.Work.Run).OrderBy(static run => run.Key)
            .Select(static run => new ViewRun(run.Key, toSeq(run.GroupBy(static job => job.Entry.Id).Select(static tries => tries.Last())).Strict()))).Strict();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class ViewRendering {
    private static readonly Atom<long> s_changes = Atom(0L);
    private static readonly Atom<Option<PushAttachment>> s_picture = Atom(Option<PushAttachment>.None);
    private static readonly Ref<Option<ForkIO<Unit>>> s_power = Ref(Option<ForkIO<Unit>>.None);
    private static readonly Ref<bool> s_unwritable = Ref(value: false);

    internal static RenderProgram<ViewWork, ViewFrames> Program { get; } = new(nameof(Darkroom), 1, Opened);

    internal static HostEvent<Unit> Changed { get; } = HostEvent.Of(s_changes).Signal() + RenderWorker.Changed;

    internal static IO<Unit> Signal => s_changes.SwapIO(static revision => revision + 1).Map(unit);

    internal static IO<Unit> Follow
        => from slot in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
           from assigned in QueueRun.Assigned
           let watch = Scopes.Replace(slot,
               from settings in QueueSettings.Read
               from queue in settings.Queue
               from watched in queue.Changed(settings.Interval).Within(static _ => Signal)
               from working in when(settings.Stays && assigned.IsNone, Start(queue.Folder)).As()
               select working)
               | @catch(static error => !error.Is(Errors.Cancelled), static error => IO.lift(() => Session.Failed(error)))
           from watching in watch
           from followed in PlugInSettings.Stored.Changed(_ => +watch >> Signal)
           select unit;

    // --- [SUBMISSION]

    internal static IO<Unit> Submit(RhinoDoc doc, RenderQueue queue, Seq<(ViewWork Work, double Weight)> views, int priority, Option<NodaTime.Duration> delay)
        => from stamp in DocumentStamp.Of(doc)
           from jobs in IO.lift(views.Traverse(view => from key in view.Work.Key(stamp)
                                                       from job in Program.Job(view.Work.Entry.Label, view.Work.Entry.Frames, view.Work)
                                                       select job with {
                                                           Weight = view.Weight,
                                                           Priority = priority,
                                                           Key = Some(key),
                                                           Delay = delay.IfNone(NodaTime.Duration.Zero),
                                                       }).As())
           from submitted in queue.Submit(doc, jobs)
           from told in Signal
           select unit;

    internal static IO<Unit> Resume(ViewRun run)
        => from settings in QueueSettings.Read
           from queue in settings.Queue
           from resumed in run.Jobs.Filter(static job => job.Unfinished).IterM(job => queue.Resume(job.Job.Id).Map(unit))
           from started in Start(queue.Folder)
           select unit;

    // --- [WORKER]

    internal static IO<Unit> Start(FolderPath folder) => IO.lift(() => ignore(Session.StartAsync(Rendered(folder), nameof(ViewRendering))));

    internal static IO<Unit> Rendered(FolderPath folder)
        => After(None) >> QueueSettings.Read.Bind(settings => {
            RenderQueue queue = RenderQueue.In(folder);
            IO<Unit> work = new RenderWorker(queue, [Program with { Finish = (doc, turn) => Finished(queue, doc, turn) }]) {
                Clock = DarkroomPlugIn.Clock, Failure = settings.Failure, FrameRetries = settings.FrameRetries, Retries = settings.Retries, Delay = settings.Delay,
                Interval = settings.Interval, Silence = settings.Silence, Lead = settings.Lead,
                Stays = from assigned in QueueRun.Assigned from current in QueueSettings.Read from shared in current.Queue select assigned.IsNone && current.Stays && shared.Folder == folder,
                Report = happened => Reported(queue, happened),
            }.Run;
            return (settings.KeepAwake ? MachinePower.Awake(nameof(Darkroom), work) : work)
                | @catch(static error => !error.Is(Errors.Cancelled), error => NoticeSender.Notify(settings.Notices, new QueueNotice.Failed(error)));
        }).Ensuring(Signal);

    // --- [VIEWS]

    private static IO<JobPlan> Opened(RhinoDoc doc, RenderTurn<ViewWork, ViewFrames> turn)
        => from settings in QueueSettings.Read
           from stamp in DocumentStamp.Of(doc)
           let view = turn.Work.Alone with { Saved = HashMap((turn.Work.Entry.Id, toHashSet(turn.Job.Rendered.Map(static frame => frame.Number)))) }
           from draft in QueuePlan.Inspect(doc, view, settings, new QueuePlan.Retention(turn.Job.Id, stamp,
               frame => when(!turn.Job.Rendered.Exists(saved => saved.Number == frame.Moment), turn.Keep(held => held.IfNone(static () => new ViewFrames([])).With(frame))).As(),
               (frame, error) => turn.Keep(held => held.IfNone(static () => new ViewFrames([])).Without(frame, error.Message))))
           from found in QueueChecks.Find(draft, view, new QueueTarget.Here(), settings)
           from accepted in IO.lift(found.Accepted)
           from planned in IO.lift(draft.Entries.Head.ToFin(Fault.Of(FinishingReason.Missing, turn.Work.Entry.Id)))
           from graded in when(turn.Work.Grade.IsNone, turn.Keep(held => held.IfNone(static () => new ViewFrames([])) with { Grade = Some(planned.FrozenGrade) })).As()
           select planned.Job;

    [Description("Writes what belongs to the whole run once its last view has ended, and keeps a picture for the notice")]
    private static IO<Unit> Finished(RenderQueue queue, RhinoDoc doc, RenderTurn<ViewWork, ViewFrames> turn)
        => from settings in QueueSettings.Read
           from jobs in queue.Read(Program)
           from closed in Run(jobs, turn.Job).Filter(static run => run.Finished).Traverse(run =>
               Delivered(doc, turn.Work) >> Pictured(doc, settings, run.Jobs)).As()
           select unit;

    private static IO<Unit> Delivered(RhinoDoc doc, ViewWork work)
        => when(work.Output.Delivers && work.Output.ExportLut,
            from current in LookLibrary.ReadWithGrade(doc)
            from request in DeliveryRequest.Of(doc, work.Output with { Targets = [], ExportStMap = false, Proof = None }, current.Looks, current.Grade.ActiveLook, current.Grade.Stack, [], date: work.Date, document: work.Document)
            from plan in DeliveryPlan.Of(request)
            from published in DeliveryReading.Publish(doc, plan)
            select unit).As();

    private static IO<Unit> Pictured(RhinoDoc doc, QueueSettings settings, Seq<ViewJob> views)
        => views.Filter(_ => settings.Notices.Phone && settings.Notices.Topic.IsSome)
            .Choose(static view => from print in toSeq(view.Committed.Values.OrderBy(static frame => frame.Moment.To())).Head from grade in view.Work.Grade select (Print: print, Grade: grade)).Head
            .Traverse(row => (from grade in IO.lift(ViewWork.Decoded(row.Grade)) from picture in KeptFrames.PhonePicture(doc, row.Print, grade) select picture)
                | @catch(static error => !error.Is(Errors.Cancelled), static error => IO.lift(() => Session.Failed(error)).Map(static _ => Option<PushAttachment>.None))).As()
            .Bind(static found => s_picture.SwapIO(_ => found.Flatten())).Map(unit);

    // --- [NOTICES]

    private static Option<ViewRun> Run(Seq<QueuedJob> jobs, QueuedJob job) => ViewRun.Of(jobs).Find(run => run.Jobs.Exists(held => held.Job.Id == job.Id));

    private static IO<Unit> Reported(RenderQueue queue, QueueEvent happened)
        => QueueSettings.Read.Bind(settings => happened switch {
            QueueEvent.Started started => Told(settings, started.Job, Run(started.Queue, started.Job).Filter(static run => run.Started.IsNone)
                .Map<QueueNotice>(static run => new QueueNotice.Started(run.Jobs.Count, run.Jobs.Sum(static job => (long)job.Job.Frames)))),
            QueueEvent.Saved { Job: var job, Forecast: var forecast } => s_unwritable.Exchange(static _ => false).Map(unit) >> IO.lift(() => Session.Logger.Filter(static logger => logger.IsEnabled(LogLevel.Information))
                    .Iter(logger => job.Rendered.Last.Iter(frame => Rendered(logger, job.Title, job.Saved, job.Frames, frame.Setup, frame.Render, frame.Save))))
                >> queue.Now.Bind(now => Told(settings, job, forecast.Bind(jobs => Run(jobs, job)).Bind(static run => run.Finishes)
                    .Map<QueueNotice>(finish => new QueueNotice.Estimate(finish - now, finish)))),
            QueueEvent.Settled settled => Run(settled.Queue, settled.Job).Filter(static run => run.Ended).Traverse(run => Ended(queue, settings, settled, run)).As().Map(unit),
            QueueEvent.Failed { Again: true, Reason: var reason } lost when StorageReason.Fenced.IsCauseOf(reason) => Told(settings, lost.Job, Some<QueueNotice>(
                new QueueNotice.Failed(Error.New(Wording.Write(LocalText.Culture, "Notice.Queue.TakenOver", ("view", lost.Job.Title)), reason)))),
            QueueEvent.Failed { Again: true, Reason: var reason } held when StorageReason.Full.IsCauseOf(reason) || reason.Only(RhinoReason.Unwritable) =>
                s_unwritable.Exchange(static _ => true).Bind(known => Told(settings, held.Job, Conversions.Present<QueueNotice>(!known, new QueueNotice.Held(held.Job.Title)))),
            QueueEvent.Rendering or QueueEvent.Failed => unitIO,
        }).Ensuring(Signal);

    private static IO<Unit> Told(QueueSettings settings, QueuedJob job, Option<QueueNotice> notice, Option<(string Caption, IO<Unit> Run)> action = default)
        => notice.Traverse(told => NoticeSender.Notify(settings.Notices, told, action, job.Origin)).As().Map(unit);

    private static IO<Unit> Ended(RenderQueue queue, QueueSettings settings, QueueEvent.Settled settled, ViewRun run)
        => !run.Finished
            ? Told(settings, settled.Job, Some<QueueNotice>(QueueNotice.Stopped.Of(run)), Some((Wording.Write(LocalText.Culture, "Run.Resume"), Resume(run))))
            : from armed in settings.After.Filter(_ => settled.Queue.ForAll(static job => job.Ended)).Traverse(Armed).As()
              from picture in s_picture.SwapIO(identity)
              from told in Told(settings, settled.Job, Some<QueueNotice>(new QueueNotice.Complete(run.Jobs.Count(static job => job.Job.State is JobState.Finished), run.Jobs.Count,
                      run.Jobs.Choose(static job => job.LeftOut.Map(reason => (job.Job.Title, reason))).Strict(), picture) {
                  Lacking = run.Jobs.Choose(static job => job.Omitted.Map(reason => (job.Job.Title, reason))).Strict(),
              }),
                  armed.Map(static _ => (Caption: Wording.Write(LocalText.Culture, "Picture.Cancel"), Run: After(None)))
                      || settled.Job.Origin.Map(doc => run.Jobs.Filter(static job => job.Unfinished).Map(static job => job.Entry.Id).Strict() switch {
                          [] => (Caption: Wording.Write(LocalText.Culture, "Results.Review"), Run: QueueSession.Review(doc)),
                          var failed => (Caption: Wording.Write(LocalText.Culture, "Results.Retry"), Run: QueueRun.Retry(doc, failed)),
                      }))
                  .Bind(_ => armed.Traverse(enable => queue.Read(Program).Bind(jobs => IO.lift(() => ignore(enable.TrySetResult(jobs.ForAll(static job => job.Ended)))))).As())
                  .Ensuring(IO.lift(() => armed.Iter(static enable => ignore(enable.TrySetResult(result: false)))))
              from cleared in s_picture.SwapIO(static _ => None)
              select unit;

    // --- [POWER]

    private static IO<TaskCompletionSource<bool>> Armed(MachinePower power)
        => from enable in IO.lift(static () => new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously))
           from fork in Session.Waited(enable.Task.WaitAsync).Bind(allowed => allowed ? power.RunWith(DarkroomPlugIn.Clock) : unitIO).Fork()
           from registered in After(Some(fork))
           select enable;

    internal static IO<Unit> After(Option<ForkIO<Unit>> next)
        => s_power.Exchange(_ => next).Bind(static prior => prior.Traverse(static fork => fork.Cancel).As()).Map(unit);

    [LoggerMessage(LogLevel.Information, "{View}: {Saved} of {Frames} frames saved, setup {Setup}, render {Render}, save {Save}")]
    private static partial void Rendered(ILogger logger, string view, int saved, int frames, NodaTime.Duration setup, NodaTime.Duration render, NodaTime.Duration save);
}
