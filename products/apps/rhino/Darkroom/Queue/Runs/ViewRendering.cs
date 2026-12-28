using Darkroom.Looks;
using Darkroom.Output.Delivery;
using Darkroom.Queue.Frames;
using Darkroom.Queue.Planning;
using NodaTime;
using Rasm.Processes;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Queues;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;
using Rasm.Traversals;
using Rhino;

namespace Darkroom.Queue.Runs;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ViewJob(QueuedJob Job, ViewWork Work, HashMap<int, KeptGeneration> Frames) {
    internal QueuedRender Entry => Work.Entry;

    internal Seq<SequenceNumber> Completed => Job.Progress.Map(static held => held.Completed).IfNone([]);

    internal Option<string> Failure => Job.Progress.Bind(static held => held.Failure);

    internal Option<string> LeftOut => Job.State is JobState.Failed failed ? Some(failed.Reason) : None;

    internal bool Active => Job.State is JobState.Rendering or JobState.Waiting { For: JobWait.Person };

    internal bool Delivering => Active && Job.Saved >= Job.Frames;

    internal bool Deferred => Job.State is JobState.Waiting && !Active && Failure.IsSome;

    internal bool Unfinished => Job.State is JobState.Failed or JobState.Cancelled;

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

    internal Option<Instant> Started => Jobs.Choose(static job => job.Job.Progress.Map(static held => held.Started)).Fold(Option<Instant>.None, static (first, at) => Some(first.Map(held => Instant.Min(held, at)).IfNone(at)));

    internal Option<Instant> EndedAt => Ended ? Last(Jobs.Choose(static job => job.EndedAt)) : None;

    internal Option<Instant> Finishes
        => Jobs.Filter(static job => !job.Job.Ended).Traverse(static job => job.Job.Finishes).As().Bind(Last);

    internal Option<ViewJob> Find(Guid entry) => Jobs.Find(job => job.Entry.Id == entry);

    private static Option<Instant> Last(Seq<Instant> times) => times.Fold(Option<Instant>.None, static (last, at) => Some(last.Map(held => Instant.Max(held, at)).IfNone(at)));

    internal static Seq<ViewRun> Of(QueueReading reading, RenderProgram<ViewWork, ViewFrames> program)
        => toSeq(reading.Jobs.Choose(job => program.Read(job).ToOption().Map(held => new ViewJob(job, held.Work, held.Kept.Map(static kept => kept.Frames).IfNone([]))))
            .OrderBy(static job => job.Job.Id).GroupBy(static job => job.Work.Run).OrderBy(static run => run.Key)
            .Select(static run => new ViewRun(run.Key, toSeq(run.GroupBy(static job => job.Entry.Id).Select(static tries => tries.Last())).Strict()))).Strict();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class ViewRendering {
    private static readonly Ref<HashMap<FolderPath, bool>> s_workers = Ref(HashMap<FolderPath, bool>());
    private static readonly Atom<long> s_changes = Atom(0L);
    private static readonly Atom<Option<PushAttachment>> s_picture = Atom(Option<PushAttachment>.None);
    private static readonly Ref<Option<ForkIO<Unit>>> s_power = Ref(Option<ForkIO<Unit>>.None);

    internal static RenderProgram<ViewWork, ViewFrames> Program { get; } = new(nameof(Darkroom), 1, DictionaryCodec.Info<ViewWork>(), DictionaryCodec.Info<ViewFrames>(), Opened);

    internal static HostEvent<Unit> Changed { get; } = HostEvent.Of(s_changes).Signal() + RenderWorker.Changed;

    internal static IO<Unit> Signal => s_changes.SwapIO(static revision => revision + 1).Map(unit);

    internal static IO<Unit> Follow
        => from slot in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
           let watch = Scopes.Replace(slot,
               from settings in QueueSettings.Read
               from queue in settings.Queue
               from watched in queue.Changed(settings.Interval).Within(static _ => Signal)
               from working in when(settings.Stays, Start(queue.Folder)).As()
               select working)
               | @catch(static error => !error.Is(Errors.Cancelled), static error => IO.lift(() => Session.Failed(error)))
           from watching in watch
           from followed in PlugInSettings.Stored.Changed(_ => +watch >> Signal)
           select unit;

    // --- [DOCUMENTS]

    internal static IO<Func<QueuedJob, bool>> Belonging(RhinoDoc doc)
        => IO.lift<Func<QueuedJob, bool>>(() => {
            uint serial = doc.RuntimeSerialNumber;
            Option<FilePath> source = Conversions.Present(doc.Path).Bind(static path => FilePath.From(path).ToOption());
            return job => source.Exists(path => job.Source == Some(path)) || (job.Document == serial && job.Author.Exists(static author => author.IsCurrent()));
        }).OnMainThread;

    internal static IO<Option<RhinoDoc>> Origin(QueuedJob job)
        => IO.lift(() => job.Author.Filter(static author => author.IsCurrent()).Bind(_ => Optional(RhinoDoc.FromRuntimeSerialNumber(job.Document)))
            || job.Source.Bind(static path => Optional(RhinoDoc.FromFilePath(path.To())))).OnMainThread;

    // --- [SUBMISSION]

    internal static IO<Unit> Submit(RhinoDoc doc, RenderQueue queue, Seq<(ViewWork Work, double Weight)> views, int priority, Option<NodaTime.Duration> delay)
        => from stamp in DocumentStamp.Of(doc)
           from now in queue.Now
           from jobs in IO.lift(views.Traverse(view => from key in view.Work.Key(stamp)
                                                       from job in Program.Job(view.Work.Entry.Label, view.Work.Entry.Frames, view.Work)
                                                       select job with {
                                                           Weight = view.Weight,
                                                           Priority = priority,
                                                           Key = Some(key),
                                                           State = new JobState.Waiting(new JobWait.Start(now + delay.IfNone(NodaTime.Duration.Zero))),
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

    internal static IO<bool> Working(FolderPath folder) => s_workers.ValueIO.Map(held => held.ContainsKey(folder));

    internal static IO<Unit> Start(FolderPath folder) => IO.lift(() => ignore(Session.StartAsync(Rendered(folder), nameof(ViewRendering))));

    internal static IO<Unit> Rendered(FolderPath folder)
        => s_workers.Exchange(held => held.AddOrUpdate(folder, held.ContainsKey(folder))).Bind(prior => prior.ContainsKey(folder) ? unitIO
            : After(None) >> Signal >> Monad.recur(unit, _ => Round(folder)).As()
                .Ensuring(_ => s_workers.Exchange(held => held.Remove(folder)).Map(unit) >> Signal));

    private static IO<Next<Unit, Unit>> Round(FolderPath folder)
        => from settings in QueueSettings.Read
           let queue = RenderQueue.In(folder)
           let work = new RenderWorker(queue, [Program with { Finish = (doc, turn) => Finished(queue, doc, turn) }]) {
               Clock = DarkroomPlugIn.Clock, Failure = settings.Failure, Retries = settings.Retries, Delay = settings.Delay,
               Interval = settings.Interval, Silence = settings.Silence, Lead = settings.Lead,
               Stays = from current in QueueSettings.Read from shared in current.Queue select current.Stays && shared.Folder == folder,
               Report = happened => Reported(queue, happened),
           }.Run
           from ran in (settings.KeepAwake ? MachinePower.Awake(nameof(Darkroom), work) : work)
               | @catch(static error => !error.Is(Errors.Cancelled), error => NoticeSender.Notify(settings.Notices, new QueueNotice.Failed(error)))
           from prior in s_workers.Exchange(held => held.Find(folder).Exists(identity) ? held.SetItem(folder, value: false) : held.Remove(folder))
           select prior.Find(folder).Exists(identity) ? Next.Loop<Unit, Unit>(unit) : Next.Done<Unit, Unit>(unit);

    // --- [VIEWS]

    private static IO<JobPlan> Opened(RhinoDoc doc, RenderTurn<ViewWork, ViewFrames> turn)
        => from settings in QueueSettings.Read
           from stamp in DocumentStamp.Of(doc)
           let view = turn.Work.Alone with { Saved = HashMap((turn.Work.Entry.Id, turn.Job.Progress.Map(static held => toHashSet(held.Completed)).IfNone([]))) }
           from draft in QueuePlan.Inspect(doc, view, settings, new QueuePlan.Retention(turn.Job.Id, stamp,
               frame => turn.Keep(held => held.IfNone(static () => new ViewFrames([])).With(frame))))
           from found in QueueChecks.Find(draft, view, new QueueTarget.Here(), settings)
           from accepted in IO.lift(found.Accepted)
           from planned in IO.lift(draft.Entries.Head.ToFin(Fault.Of(FinishingReason.Missing, turn.Work.Entry.Id)))
           select planned.Job;

    private static IO<Unit> Finished(RenderQueue queue, RhinoDoc doc, RenderTurn<ViewWork, ViewFrames> turn)
        => from settings in QueueSettings.Read
           from reading in queue.Read(Program)
           from kept in turn.Kept
           let job = new ViewJob(turn.Job, turn.Work, kept.Map(static held => held.Frames).IfNone([]))
           let views = Run(reading, turn.Job).Map(run => run.Jobs.Map(held => held.Job.Id == turn.Job.Id ? job : held)).IfNone([job]).Strict()
           from closed in when(views.ForAll(static view => view.Job.Ended || view.Job.Saved >= view.Job.Frames),
               Delivered(doc, turn.Work.Alone, views.Filter(static view => !view.Completed.IsEmpty)) >> Pictured(doc, settings, views)).As()
           select unit;

    private static IO<Unit> Delivered(RhinoDoc doc, ViewSet set, Seq<ViewJob> views)
        => !set.HasSidecars ? unitIO :
            from current in LookLibrary.ReadWithGrade(doc)
            from plan in DeliveryPlan.For(doc, set.Output with { Targets = [] }, current.Looks, current.Grade.ActiveLook, current.Grade.Stack, views.Map(static view => view.Entry),
                toHashMap(views.Map(static view => (view.Entry.Id, toHashSet(view.Completed)))), set.Date, set.Document,
                Some(toHashMap(views.Map(static view => (view.Entry.Id, view.Committed)))), toHashMap(views.Map(static view => (view.Entry.Id, view.Work.Grade))))
            from published in DeliveryReading.Publish(doc, plan)
            select unit;

    private static IO<Unit> Pictured(RhinoDoc doc, QueueSettings settings, Seq<ViewJob> views)
        => views.Filter(_ => settings.Notices.Phone && settings.Notices.Topic.IsSome)
            .Choose(static view => toSeq(view.Committed.Values.OrderBy(static frame => frame.Moment.To())).Head.Map(print => (view.Work, Print: print))).Head
            .Traverse(row => (from grade in IO.lift(ViewWork.Decoded(row.Work.Grade)) from picture in KeptFrames.PhonePicture(doc, row.Print, grade) select picture)
                | @catch(static error => !error.Is(Errors.Cancelled), static error => IO.lift(() => Session.Failed(error)).Map(static _ => Option<PushAttachment>.None))).As()
            .Bind(static found => s_picture.SwapIO(_ => found.Flatten())).Map(unit);

    // --- [NOTICES]

    private static Option<ViewRun> Run(QueueReading reading, QueuedJob job) => ViewRun.Of(reading, Program).Find(run => run.Jobs.Exists(held => held.Job.Id == job.Id));

    private static IO<Unit> Reported(RenderQueue queue, QueueEvent happened)
        => QueueSettings.Read.Bind(settings => happened switch {
            QueueEvent.Started started => Told(settings, started.Job, Run(started.Queue, started.Job).Filter(static run => run.Started.IsNone)
                .Map<QueueNotice>(static run => new QueueNotice.Started(run.Jobs.Count, run.Jobs.Sum(static job => (long)job.Job.Frames)))),
            QueueEvent.Saved saved => IO.lift(() => Session.Logger.Filter(static logger => logger.IsEnabled(LogLevel.Information))
                .Iter(logger => Rendered(logger, saved.Job.Title, saved.Job.Saved, saved.Job.Frames, saved.Timing.Setup, saved.Timing.Render, saved.Timing.Save))),
            QueueEvent.Forecast forecast => queue.Now.Bind(now => Told(settings, forecast.Job, Run(forecast.Queue, forecast.Job).Bind(static run => run.Finishes)
                .Map<QueueNotice>(finish => new QueueNotice.Estimate(finish - now, finish)))),
            QueueEvent.Settled settled => Run(settled.Queue, settled.Job).Filter(static run => run.Ended).Traverse(run => Ended(queue, settings, settled, run)).As().Map(unit),
            QueueEvent.Rendering or QueueEvent.Failed => unitIO,
            QueueEvent.Lost lost => Told(settings, lost.Job, Some<QueueNotice>(new QueueNotice.Failed(lost.Reason.IfNone(() => Fault.Of(StorageReason.Fenced, lost.Job.Title))))),
        }).Ensuring(Signal);

    private static IO<Unit> Told(QueueSettings settings, QueuedJob job, Option<QueueNotice> notice, Option<(string Caption, IO<Unit> Run)> action = default)
        => notice.Traverse(told => Origin(job).Bind(origin => NoticeSender.Notify(settings.Notices, told, action, origin))).As().Map(unit);

    private static IO<Unit> Ended(RenderQueue queue, QueueSettings settings, QueueEvent.Settled settled, ViewRun run)
        => !run.Finished
            ? Told(settings, settled.Job, Some<QueueNotice>(QueueNotice.Stopped.Of(run)), Some((Wording.Write(LocalText.Culture, "Run.Resume"), Resume(run))))
            : from armed in settings.After.Filter(_ => settled.Queue.Jobs.ForAll(static job => job.Ended)).Traverse(Armed).As()
              from picture in s_picture.SwapIO(identity)
              from origin in Origin(settled.Job)
              from told in Told(settings, settled.Job, Some<QueueNotice>(new QueueNotice.Complete(run.Jobs.Count(static job => job.Job.State is JobState.Finished), run.Jobs.Count,
                      run.Jobs.Choose(static job => job.LeftOut.Map(reason => (job.Job.Title, reason))).Strict(), picture)),
                  armed.Map(static _ => (Caption: Wording.Write(LocalText.Culture, "Picture.Cancel"), Run: After(None)))
                      || origin.Map(static doc => (Caption: Wording.Write(LocalText.Culture, "Results.Review"), Run: QueueSession.Review(doc))))
                  .Bind(_ => armed.Traverse(enable => queue.Read(Program).Bind(reading => IO.lift(() => ignore(enable.TrySetResult(reading.Jobs.ForAll(static job => job.Ended)))))).As())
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
