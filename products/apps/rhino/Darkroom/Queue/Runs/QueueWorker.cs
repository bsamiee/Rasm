using Darkroom.Interface.Views;
using Darkroom.Looks;
using Darkroom.Queue.Frames;
using Darkroom.Queue.Planning;
using NodaTime;
using Rasm.Hosting;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.RhinoCommon.UI;
using Rasm.Storage.Records;
using Rasm.Traversals;
using Rhino;

namespace Darkroom.Queue.Runs;

// --- [WORKER] --------------------------------------------------------------------------

internal sealed partial class QueueWorker(Store store, Lease<QueueJob, QueueProgress> lease, QueueSettings settings, Instant started) : IDisposable {
    private static readonly Atom<HashMap<WorkId, QueueWorker>> s_active = Atom(HashMap<WorkId, QueueWorker>());
    private static readonly Atom<HashMap<string, Guid>> s_partitions = Atom(HashMap<string, Guid>());
    private static readonly Ref<Option<ForkIO<Unit>>> s_power = Ref(Option<ForkIO<Unit>>.None);

    private readonly Atom<QueueProgress> _progress = Atom((lease.Resume || lease.Data.Continuation).IfNone(() => QueueProgress.Start(lease.Data, started)));
    private readonly Atom<Option<TaskCompletionSource<Unit>>> _pause = Atom(Option<TaskCompletionSource<Unit>>.None);
    private readonly CancellationTokenSource _stop = new();
    private readonly Atom<Option<RhinoDoc>> _document = Atom(Option<RhinoDoc>.None);
    private Option<(string Filename, ReadOnlyMemory<byte> Picture)> _picture;

    internal QueueJob Job => lease.Data;

    internal bool Paused => _pause.Value.IsSome;
    internal bool Open => _document.Value.IsSome;

    private static IO<Instant> Clock => IO.lift(static () => DarkroomPlugIn.Now);

    internal static IO<Option<QueueWorker>> Active(Option<WorkId> id) => s_active.ValueIO.Map(workers => id.Bind(workers.Find));

    internal static IO<Option<RenderSession>> Capture(RhinoDoc doc, Func<QueueJob, bool> belongs)
        => s_active.ValueIO.Bind(workers => toSeq(workers.Values).Find(worker => belongs(worker.Job))
            .Map(static worker => worker.Current).IfNone(() => RenderJob.Current(doc)));

    internal IO<Option<RenderSession>> Current
        => _document.ValueIO.Bind(static document => document.Traverse(RenderJob.Current).As().Map(static session => session.Flatten()));

    internal IO<Unit> Stop => IO.liftAsync(() => _stop.CancelAsync().ToUnit());

    public void Dispose() => _stop.Dispose();

    // --- [PARTITIONS]

    internal static IO<Unit> Start(string partition, QueueSettings settings) {
        LeaseRunnerOptions options = Options(settings);
        Operation<bool> pending = QueueStore.Summaries(new WorkFilter(Limit: Some(1), Partition: Some(partition), Statuses: [WorkStatus.Ready]))
            .Map(static available => !available.IsEmpty);
        IO<Unit> work =
            from worker in WorkerId.Current
            from ran in IO.liftAsync(env => Task.Run(() => QueueStore.Open(settings).Using(open =>
                Work.RunWorker(open, Claim(worker, partition, options.LeaseDuration), pending, options, lease => Execute(open, lease, settings, options)))
                .RunAsync(env).AsTask(), env.Token))
            select unit;

        return (from token in IO.lift(Guid.CreateVersion7)
                from active in Scopes.Acquired(s_partitions.SwapIO(known => known.TryAdd(partition, token)),
                    _ => s_partitions.SwapMaybeIO(known => Conversions.Present(known.Find(partition) == Some(token), known.Remove(partition))).Map(unit))
                from ran in when(active.Find(partition) == Some(token),
                    After(None) >> (settings.KeepAwake ? MachinePower.Awake(nameof(Darkroom), work) : work)).As()
                select unit).Bracket();
    }

    private static Operation<Option<Lease<QueueJob, QueueProgress>>> Claim(WorkerId worker, string partition, NodaTime.Duration length)
        => Operation.Transaction(scoped =>
               from now in Clock
               from occupied in scoped.Run(QueueStore.Summaries(new WorkFilter(Statuses: [WorkStatus.Leased])))
               from waiting in occupied.Exists(work => work.VisibleAt > now)
                   ? IO.pure(value: true)
                   : scoped.Run(QueueStore.Items(new WorkFilter(Partition: Some(partition), Statuses: [WorkStatus.Ready])))
                       .Bind(ready => ready.Filter(item => item.VisibleAt <= now).Choose(static item => item.Data.Parent).Distinct()
                           .MapM(Alive).Map(static parents => parents.Exists(identity)))
               from claimed in waiting ? IO.pure(Seq<Lease<QueueJob, QueueProgress>>())
                   : scoped.Run(Work.Lease(QueueStore.Name, worker, length, QueueJob.Codec, QueueProgress.Codec,
                       count: 1, partition: Some(partition), maxActive: Some(1)))
               select claimed.Head);

    internal static IO<bool> Alive(WorkerId owner)
        => owner.IsLocalAlive() | @catch(static error => error.IsType<Fault<StorageReason>>(), static _ => IO.pure(value: false));

    internal static IO<Unit> Resume(WorkId id, string partition, QueueSettings settings)
        => QueueStore.Use(settings, store => store.Run(Operation.Transaction(scoped =>
               from read in scoped.Run(QueueStore.Summaries(new WorkFilter(Id: Some(id))))
               from current in IO.lift(read.Head.ToFin(Fault.Of(DarkroomReason.Missing, id)))
               from released in current.Status switch {
                   WorkStatus.Cancelled or WorkStatus.DeadLettered => scoped.Run(Work.Release(QueueStore.Name, id, new ReleaseAction.Requeue(None))),
                   WorkStatus.Leased => scoped.Run(Work.Release(QueueStore.Name, id, new ReleaseAction.Reclaim(Some(settings.Heartbeat.Silence)))),
                   WorkStatus.Ready => IO.pure(value: true),
                   WorkStatus.Completed => IO.pure(value: false),
               }
               from accepted in IO.lift(Fault.Unless(released, DarkroomReason.Busy, id))
               select unit)))
            >> IO.lift(() => ignore(Session.StartAsync(Start(partition, settings))));

    // --- [LEASES]

    private static LeaseRunnerOptions Options(QueueSettings settings) {
        NodaTime.Duration interval = settings.Heartbeat.Interval;
        NodaTime.Duration silence = settings.Heartbeat.Silence;
        LeaseRunnerOptions lease = new(silence, interval < silence ? interval : silence / 2, DarkroomPlugIn.Clock);
        return lease with {
            InitialBackoff = NodaTime.Duration.Min(lease.InitialBackoff, interval),
            MaxBackoff = interval,
            BusyRetryDelay = NodaTime.Duration.Min(lease.BusyRetryDelay, lease.HeartbeatInterval),
            OnFailure = error => new WorkOutcome.Retry(settings.Delay, Some(error.Message)),
            StopWhenIdle = true,
        };
    }

    private static IO<Unit> Execute(Store store, Lease<QueueJob, QueueProgress> lease, QueueSettings settings, LeaseRunnerOptions options)
        => (from now in Clock
            from worker in use(() => new QueueWorker(store, lease, settings, now))
            from outcome in Scopes.Acquired(s_active.SwapIO(active => active.AddOrUpdate(lease.Id, worker)),
                    _ => s_active.SwapIO(active => active.Remove(lease.Id)).Map(unit))
                .Bind(_ => Work.ExecuteLease(store, lease, options, worker.Render))
                .Bracket()
            from signalled in QueueStore.Signal
            from environment in IO.env
            from finished in environment.Token.IsCancellationRequested ? IO.fail<Unit>(Errors.Cancelled) : worker.Complete(outcome)
            select unit).Bracket();

    private IO<WorkOutcome> Render(LeaseScope<QueueJob, QueueProgress> scope)
        => IO.liftVAsync(async env => {
            using CancellationTokenSource source = CancellationTokenSource.CreateLinkedTokenSource(env.Token, _stop.Token);
            using EnvIO linked = EnvIO.New(resources: null, token: source.Token, source: source, syncContext: env.SyncContext);
            try {
                return await Job.Open().Use(doc =>
                    (from registered in Scopes.Acquired(_document.SwapIO(_ => Some(doc)), _ => _document.SwapIO(static _ => None).Map(unit))
                     from closing in DocumentEvents.Closing.In(doc).Within(_ => Stop)
                     from opening in _progress.ValueIO
                     from rendered in opening.DeliveringAt.IsSome ? Job.Deliver(doc, opening) : Running(doc, scope)
                     from final in _progress.ValueIO
                     from image in CompletionImage(doc, final)
                     from stored in IO.lift(() => ignore(_picture = image))
                     select (WorkOutcome)new WorkOutcome.Complete()).Bracket()).RunAsync(linked).ConfigureAwait(false);
            } catch (OperationCanceledException) when (source.IsCancellationRequested) {
                return Errors.Cancelled.Throw<WorkOutcome>();
            }
        });

    internal IO<Unit> Toggle(bool pause) {
        return _pause.ValueIO.Bind(parked => parked.Match(
            Some: gate => when(!pause, IO.lift(() => ignore(gate.TrySetResult(unit)))).As(),
            None: () => Current.Bind(session => session.Match(Some: Apply, None: () => pause ? Hold(None) : unitIO))));

        IO<Unit> Apply(RenderSession session) => session.State.Bind(state => (pause, state) switch {
            (false, { Status: RenderStatus.Paused }) => session.SetPaused(paused: false),
            (false, _) or (true, { Status: RenderStatus.Paused }) => unitIO,
            (true, { Status: RenderStatus.Rendering, CanPause: true }) => session.SetPaused(paused: true),
            (true, { Status: RenderStatus.Rendering or RenderStatus.Initializing or RenderStatus.Waiting or RenderStatus.Quiescent }) => Hold(Some(session.Stop)),
            (true, _) => Hold(None),
        });
    }

    private IO<Unit> Hold(Option<IO<Unit>> stop)
        => (from gate in IO.lift(static () => new TaskCompletionSource<Unit>(TaskCreationOptions.RunContinuationsAsynchronously))
            from parked in _pause.SwapIO(current => current || Some(gate))
            from stopped in stop.Filter(_ => parked == Some(gate))
                .Traverse(cancel => cancel | @catch(error => Withdraw(gate) >> IO.fail<Unit>(error))).As()
            select unit).Uninterrupted;

    private IO<Unit> Withdraw(TaskCompletionSource<Unit> gate)
        => _pause.SwapMaybeIO(current => Conversions.Present(current == Some(gate), Option<TaskCompletionSource<Unit>>.None)).Map(unit);

    private IO<Unit> AwaitTurn
        => _pause.ValueIO.Bind(parked => parked.Traverse(gate => Session.Waited(gate.Task.WaitAsync).Ensuring(Withdraw(gate))).As().Map(unit));

    // --- [BATCHES]

    private IO<Unit> Running(RhinoDoc doc, LeaseScope<QueueJob, QueueProgress> scope)
        => Prepare(doc, scope).Bind(first => Progresses.Metered<Unit>(new ProgressScope.AllDocuments(), nameof(Darkroom),
            Job.Entries.Sum(static entry => (long)entry.Frames), meter => Batch(doc, scope, first, meter)));

    private IO<QueuePlan> Prepare(RhinoDoc doc, LeaseScope<QueueJob, QueueProgress> scope)
        => from held in _progress.ValueIO
           let job = Job with { Continuation = Some(held), Grades = Job.GradesAt(Some(held)) }
           from stamp in DocumentEvents.Stamp(doc)
           from draft in QueuePlan.Inspect(doc, job, settings, new QueuePlan.Retention(lease.Id, lease.Partition, stamp, held.Recaptures,
               frame => AwaitTurn >> _progress.SwapIO(current => current.Kept(frame)).Map(unit)))
           from checkedViews in QueueChecks.Find(draft, job, new QueueTarget.Here(), settings)
           from accepted in IO.lift(QueueChecks.Global(checkedViews).Accepted)
           let plan = draft.Without(QueueChecks.Refused(checkedViews.Found))
           let refused = QueueChecks.Reasons(checkedViews)
           from available in IO.lift(plan.Batch.Failure is TakeFailure.Stop || job.Entries.Map(static (entry, index) => (entry, index))
               .Exists(row => refused.ContainsKey(row.index) && held.Take(row.entry.Id).Exists(static take => take.Pending.IsSome)) ? checkedViews.Accepted : unit)
           from now in Clock
           from saved in Save(scope, prior => prior.Accepted(plan, job, refused, now))
           select plan;

    private IO<Unit> Batch(RhinoDoc doc, LeaseScope<QueueJob, QueueProgress> scope, QueuePlan first, WorkProgress<Unit> meter) {
        IO<Unit> RenderBatch(QueuePlan plan, RenderBatch batch)
            => plan.Entries.IsEmpty ? unitIO : Monad.recur(unit, _ => _progress.ValueIO
                .Bind(progress => batch.Run(doc, Report(scope, meter, plan.Entries), Some(new BatchProgress(plan.Entries.Map(row => progress.Batch.ByTake[row.Entry.Id]).Strict()))))
                .Map(static _ => Next.Done<Unit, Unit>(unit))
                | @catch(error => error.Is(Errors.Cancelled) && Paused, _ => AwaitTurn.Map(static _ => Next.Loop<Unit, Unit>(unit)))).As();

        return from origin in IO.lift(Job.OpenOrigin).OnMainThread
               from announced in when(lease.Attempt is 1 && lease.Resume.IsNone,
                   NoticeSender.Default.Notify(settings.Notices, new QueueNotice.Started(first.Batch.Takes.Count, first.Batch.Frames), document: origin)).As()
               from sampled in Conversions.Present(settings.SampleEstimate && lease.Resume.IsNone && Job.Continuation.IsNone, first)
                   .Map(plan => plan.Sample(settings.SampleFrames)).Filter(sample => first.Batch.Frames > sample.Frames).Traverse(sample =>
                   from rendered in RenderBatch(first, sample)
                   from progress in _progress.ValueIO
                   from now in Clock
                   let measured = QueueEstimate.Of(Job, progress, now, Some(settings.SampleFrames))
                   from told in when(measured.Prediction.IsSome,
                       NoticeSender.Default.Notify(settings.Notices, new QueueNotice.Estimate(measured), document: origin)).As()
                   select unit).As()
               from completed in Monad.recur(first, plan =>
                   from batch in RenderBatch(plan, plan.Batch)
                   from drained in Drain(scope)
                   from next in drained.RetrySealed ? IO.pure(Next.Done<QueuePlan, Unit>(unit)) : Prepare(doc, scope).Map(Next.Loop<QueuePlan, Unit>)
                   select next).As()
               from delivered in when(Job.HasSidecars,
                   from now in Clock
                   from delivering in Save(scope, was => was with { DeliveringAt = Some(now) })
                   from result in Job.Deliver(doc, delivering)
                   select result).As()
               select unit;
    }

    private IO<QueueProgress> Drain(LeaseScope<QueueJob, QueueProgress> scope)
        => _progress.ValueIO.Bind(previous => scope.Checkpoint(
                journal => journal.Run(QueueStore.RetryRequests(lease.Id))
                    .Map(requests => (Checkpoint: previous.Reopened(Job, toHashMap(requests.Map(static row => (row.Data, row.Id.To())))), Decision: requests)),
                (journal, requests) => requests.IterM(request =>
                    journal.Run(Work.Release(QueueStore.RetryQueue(lease.Id), request.Id, new ReleaseAction.Cancel())).Map(unit))))
            .Bind(result => Set(result.Checkpoint));

    private IO<QueueProgress> Save(LeaseScope<QueueJob, QueueProgress> scope, Func<QueueProgress, QueueProgress> change)
        => from previous in _progress.ValueIO
           let progress = change(previous)
           from persisted in scope.Checkpoint(progress)
           from stored in Set(progress)
           select stored;

    private IO<QueueProgress> Set(QueueProgress progress)
        => _progress.SwapIO(_ => progress).Bind(updated => QueueStore.Signal.Map(_ => updated)).Uninterrupted;

    private Func<BatchEvent, IO<Unit>> Report(LeaseScope<QueueJob, QueueProgress> scope, WorkProgress<Unit> meter, Seq<QueuePlan.PlannedTake> entries) {
        IO<Unit> Checkpoint(Func<QueueProgress, QueueProgress> change)
            => Save(scope, change).Bind(progress => IO.lift(() => meter.Report((progress.Batch.Completed, progress.Rendering
                .Bind(id => Job.Entries.Find(entry => entry.Id == id))
                .Map(entry => DarkroomWords.Write(LocalText.Culture, "Run.StatusBar", ("owner", nameof(Darkroom)), ("view", entry.Label)))
                .IfNone(nameof(Darkroom))))).OnMainThread);

        return happened => happened switch {
            BatchEvent.Rendering start => AwaitTurn >> Clock.Bind(now => Checkpoint(was => was with {
                Rendering = Some(entries[start.Take].Entry.Id),
                Position = start.Moment.Number,
                FrameStarted = Some(now),
            })),
            BatchEvent.Deferred => unitIO,
            BatchEvent.Skipped { Take: var take, Reason: var reason } => IO.lift(() => Session.Logger.Iter(logger => Skipped(logger, entries[take].Index, reason.Message))),
            BatchEvent.Saved saved =>
                from usage in ProcessUsage.Read().Try().runFin.As()
                let peak = usage.ToOption().Bind(static sample => sample.PeakBytes)
                from progress in _progress.SwapMaybeIO(prior => peak.Filter(bytes => bytes > prior.Peak).Map(bytes => prior with { Peak = bytes }))
                from logged in IO.lift(() => Session.Logger.Filter(static logger => logger.IsEnabled(LogLevel.Information)).Iter(logger =>
                    Rendered(logger, entries[saved.Take].Index, saved.Moment.Number.Map(static number => number.To()).ToNullable(),
                        saved.Timing.Setup, saved.Timing.Render, saved.Timing.Save, progress.Peak, progress.Batch.Completed)))
                select unit,
            BatchEvent.Progressed advanced => Checkpoint(was => was.Advanced(entries, advanced.Progress)),
        };
    }

    // --- [NOTICES]

    private IO<Unit> Complete(LeaseRunOutcome result)
        => from origin in IO.lift(Job.OpenOrigin).OnMainThread
           from current in _progress.ValueIO
           from told in result switch {
               LeaseRunOutcome.Finished { Outcome: WorkOutcome.Complete } => Succeeded(origin, current),
               LeaseRunOutcome.Finished { Outcome: WorkOutcome.Cancel } or LeaseRunOutcome.Cancelled =>
                   store.Run(QueueStore.Summaries(new WorkFilter(Id: Some(lease.Id)))).Bind(work =>
                       NoticeSender.Default.Notify(settings.Notices, QueueNotice.Stopped.Of(Job, current), ResumeAction(work.Head), origin)),
               LeaseRunOutcome.Finished { Outcome: WorkOutcome.Retry or WorkOutcome.DeadLetter } =>
                   store.Run(QueueStore.Summaries(new WorkFilter(Id: Some(lease.Id), Statuses: [WorkStatus.DeadLettered])))
                       .Bind(dead => dead.Head.Traverse(item => NoticeSender.Default.Notify(settings.Notices, new QueueNotice.RetriesExhausted(lease.Attempt,
                           item.Detail.IfNone(() => Fault.Of(StorageReason.Unavailable, lease.Id).Message)), ResumeAction(Some(item)), origin)).As().Map(unit)),
               LeaseRunOutcome.Lost lost => NoticeSender.Default.Notify(settings.Notices,
                   new QueueNotice.Failed(lost.Cause.IfNone(() => Fault.Of(StorageReason.Fenced, lease.Id))), document: origin),
           }
           select told;

    private Option<(string Caption, IO<Unit> Run)> ResumeAction(Option<WorkSummary> work)
        => work.Filter(static item => item.Status is WorkStatus.DeadLettered || item.HasCheckpoint)
            .Map(item => (DarkroomWords.Write(LocalText.Culture, "Run.Resume"), Resume(item.Id, item.Partition, settings)));

    private IO<Unit> Succeeded(Option<RhinoDoc> origin, QueueProgress progress) {
        return from released in Job.ReleaseSnapshot | @catch(static error => !error.Is(Errors.Cancelled), static error => IO.lift(() => Session.Failed(error)))
               let rows = progress.Matched(Job.Entries).Strict()
               let ready = rows.Count(static row => QueueProgress.Finished(row.Entry, row.Take))
               let skipped = rows.Choose(static row => row.Take.Skipped.Map(reason => (Entry: row.Entry.Label, Reason: reason)))
               from pending in HasPending
               from armed in settings.After.Filter(_ => !pending).Traverse(Armed).As()
               from told in Announce(ready, skipped, armed)
               select unit;

        IO<Unit> Announce(int ready, Seq<(string Entry, string Reason)> skipped, Option<TaskCompletionSource<bool>> power)
            => NoticeSender.Default.Notify(settings.Notices, new QueueNotice.Complete(ready, Job.Entries.Count, skipped, _picture),
                power.Map(static _ => (Caption: DarkroomWords.Write(LocalText.Culture, "Picture.Cancel"), Run: After(None)))
                    || origin.Map(doc => (Caption: DarkroomWords.Write(LocalText.Culture, "Morning.Review"), Run: QueueSession.Review(doc))), origin)
                .Bind(_ => power.Match(Some: Enable, None: () => unitIO))
                .Ensuring(IO.lift(() => power.Iter(static enable => ignore(enable.TrySetResult(result: false)))));

        IO<Unit> Enable(TaskCompletionSource<bool> enable) => HasPending.Map(queued => ignore(enable.TrySetResult(!queued)));
    }

    private IO<bool> HasPending => store.Run(QueueStore.Summaries(new WorkFilter(Limit: Some(1), Statuses: [WorkStatus.Ready, WorkStatus.Leased])))
        .Map(static rows => !rows.IsEmpty);

    private static IO<TaskCompletionSource<bool>> Armed(MachinePower power)
        => from enable in IO.lift(static () => new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously))
           from fork in Session.Waited(enable.Task.WaitAsync).Bind(allowed => allowed ? power.RunWith(DarkroomPlugIn.Clock) : unitIO).Fork()
           from registered in After(Some(fork))
           select enable;

    internal static IO<Unit> After(Option<ForkIO<Unit>> next)
        => s_power.Exchange(_ => next).Bind(static prior => prior.Traverse(static fork => fork.Cancel).As()).Map(unit);

    private IO<Option<(string Filename, ReadOnlyMemory<byte> Picture)>> CompletionImage(RhinoDoc doc, QueueProgress progress)
        => progress.Matched(Job.Entries).Find(static row => QueueProgress.Finished(row.Entry, row.Take))
            .Filter(_ => settings.Notices.Phone && settings.Notices.Topic.IsSome)
            .Bind(row => row.Take.CompletedPositions.Head.Bind(moment => progress.Generations.Find(row.Entry.Id).Bind(frames => frames.Find(moment.To())))
                .Map(frame => (row.Entry, Print: frame)))
            .Traverse(row =>
                (from current in LookLibrary.ReadWithGrade(doc)
                 from grade in IO.lift(Job.Grade(row.Entry, current.Looks, current.Grade.Stack, Some(progress)))
                 from picture in KeptFrames.PhonePicture(doc, row.Print, grade)
                 select picture)
                | @catch(static error => !error.Is(Errors.Cancelled), static error => IO.lift(() => Session.Failed(error)).Map(Option<(string, ReadOnlyMemory<byte>)>.None)))
            .As().Map(static pictures => pictures.Flatten());

    [LoggerMessage(Level = LogLevel.Warning, Message = "render queue take {Take} skipped: {Reason}")]
    private static partial void Skipped(ILogger logger, int take, string reason);

    [LoggerMessage(LogLevel.Information, "render queue take {Take} frame {Frame}: setup {Setup}, render {Render}, save {Save}, peak process memory {Peak} bytes, {Completed} frames saved")]
    private static partial void Rendered(ILogger logger, int take, int? frame, NodaTime.Duration setup,
        NodaTime.Duration render, NodaTime.Duration save, long peak, long completed);
}
