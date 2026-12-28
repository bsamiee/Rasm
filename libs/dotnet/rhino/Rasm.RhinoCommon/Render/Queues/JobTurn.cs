using System.Text.Json;
using NodaTime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.Storage;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;
using Rasm.Traversals;
using Rhino;

namespace Rasm.RhinoCommon.Render.Queues;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record RunningJob(WorkId Id, bool Paused, Option<RhinoDoc> Document, Option<RenderSession> Session);

internal sealed class JobTurn(RenderWorker worker, Store store, Lease<JsonElement, JsonElement> lease, JobRecord record, Option<JobCheckpoint> opening, RenderWork work,
    WorkerId owner, HashSet<WorkId> passed) : IDisposable {
    private static readonly Atom<HashMap<WorkId, JobTurn>> s_running = Atom(HashMap<WorkId, JobTurn>());
    private static readonly Atom<long> s_changes = Atom(0L);

    private readonly Atom<JobCheckpoint> _checkpoint = Atom(opening.IfNone(() => new JobCheckpoint(worker.Clock.GetCurrentInstant(), new JobProgress(lease.Id.To()))));
    private readonly Atom<Option<TaskCompletionSource<Unit>>> _pause = Atom(Option<TaskCompletionSource<Unit>>.None);
    private readonly Atom<Option<RhinoDoc>> _document = Atom(Option<RhinoDoc>.None);
    private readonly Atom<bool> _yields = Atom(value: false);
    private readonly CancellationTokenSource _stop = new();
    private readonly SemaphoreSlim _saving = new(1);

    private bool Paused => _pause.Value.IsSome;

    private QueuedJob Job => QueuedJob.Of(lease.Id, record, Some(_checkpoint.Value), new JobState.Rendering(owner));

    private int Tries => lease.Attempt >= _checkpoint.Value.Attempt ? lease.Attempt - _checkpoint.Value.Attempt : lease.Attempt;

    public void Dispose() {
        _stop.Dispose();
        _saving.Dispose();
    }

    // --- [CONTROL]

    internal static HostEvent<Unit> Changed { get; } = HostEvent.Of(s_changes).Signal();

    internal static IO<Seq<RunningJob>> All
        => s_running.ValueIO.Bind(static running => toSeq(running.Values).MapM(static turn =>
            from session in turn.Rendering
            select new RunningJob(turn.Job.Id, turn.Paused, turn._document.Value, session)));

    internal static IO<bool> Control(WorkId id, SessionControl control)
        => s_running.ValueIO.Bind(running => running.Find(id).Traverse(turn => control switch {
            SessionControl.Pause => turn.Toggle(pause: true),
            SessionControl.Resume => turn.Toggle(pause: false),
            SessionControl.Stop or SessionControl.Close => turn.Stopped,
        }).As()).Bind(static found => Signalled.Map(_ => found.IsSome));

    private static IO<Unit> Signalled => s_changes.SwapIO(static revision => revision + 1).Map(unit);

    private IO<Unit> Stopped => IO.liftAsync(() => _stop.CancelAsync().ToUnit());

    private IO<Option<RenderSession>> Rendering => _document.ValueIO.Bind(static held => held.Traverse(RenderJob.Current).As().Map(static found => found.Flatten()));

    private IO<Unit> Toggle(bool pause) {
        return _pause.ValueIO.Bind(parked => parked.Match(
            Some: gate => when(!pause, IO.lift(() => ignore(gate.TrySetResult(unit)))).As(),
            None: () => Rendering.Bind(session => session.Match(Some: Apply, None: () => pause ? Hold(None) : unitIO))));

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

    private IO<Unit> Released(LeaseScope<JsonElement, JsonElement> scope)
        => _pause.ValueIO.Bind(parked => parked.Traverse(gate =>
            from held in Save(scope, static checkpoint => checkpoint with { Paused = true, Frame = None })
            from resumed in Session.Waited(gate.Task.WaitAsync).Ensuring(Withdraw(gate))
            from going in Save(scope, static checkpoint => checkpoint with { Paused = false })
            select unit).As().Map(unit));

    // --- [LEASE]

    internal IO<Unit> Run(OpenModel models)
        => (from registered in Scopes.Acquired(s_running.SwapIO(running => running.AddOrUpdate(lease.Id, this)) >> Signalled,
                _ => s_running.SwapIO(running => running.Remove(lease.Id)) >> Signalled)
            from before in worker.Queue.Read(store, worker.Works)
            from told in worker.Report(new QueueEvent.Started(before.Find(lease.Id).IfNone(() => Job), before))
            from outcome in Work.ExecuteLease(store, lease, new LeaseRunnerOptions(worker.Silence, worker.Interval, worker.Clock) {
                OnFailure = error => new WorkOutcome.Retry(worker.Delay, Some(error.Message)),
                OnShutdown = static () => new WorkOutcome.Retry(NodaTime.Duration.Zero),
            }, scope => Rendered(scope, models))
            from settled in Settled(outcome)
            select unit).Bracket();

    private IO<Unit> Settled(LeaseRunOutcome outcome)
        => outcome is LeaseRunOutcome.Lost lost ? worker.Report(new QueueEvent.Lost(Job, lost.Cause)) :
            from after in worker.Queue.Read(store, worker.Works)
            let job = after.Find(lease.Id).IfNone(() => Job)
            from cleared in when(job.State is JobState.Finished, Cleared(after.Submitted(record.Submission))).As()
            from told in worker.Report(new QueueEvent.Settled(job, after))
            select unit;

    private IO<Unit> Cleared(Seq<QueuedJob> submission)
        => IO.lift(worker.Queue.Tiles(lease.Id)).Bind(RenderQueue.Removed)
            >> when(submission.ForAll(static job => job.State is JobState.Finished),
                IO.lift(worker.Queue.Model(record.Submission)).Bind(static model => IO.lift(() => File.Delete(model.To())))).As();

    private IO<WorkOutcome> Rendered(LeaseScope<JsonElement, JsonElement> scope, OpenModel models)
        => IO.liftVAsync(async env => {
            using CancellationTokenSource source = CancellationTokenSource.CreateLinkedTokenSource(env.Token, _stop.Token);
            using EnvIO linked = EnvIO.New(resources: null, token: source.Token, source: source, syncContext: env.SyncContext);
            try {
                return await Outcome(scope, models).RunAsync(linked).ConfigureAwait(false);
            } catch (OperationCanceledException) when (source.IsCancellationRequested) {
                return _yields.Value ? Yielded : Errors.Cancelled.Throw<WorkOutcome>();
            }
        });

    private static WorkOutcome Yielded => new WorkOutcome.Retry(NodaTime.Duration.Zero);

    private static bool Recoverable(Error error) => !error.Is(Errors.Cancelled) && !error.IsCancellation && !StorageReason.Fenced.IsCauseOf(error);

    private IO<WorkOutcome> Outcome(LeaseScope<JsonElement, JsonElement> scope, OpenModel models)
        => Tries > int.Max(worker.Retries, worker.Failure.Retries) + 1
            ? IO.pure<WorkOutcome>(new WorkOutcome.DeadLetter(_checkpoint.Value.Progress.PriorFailure.IfNone(() => Fault.Of(RhinoReason.Unfinished, (record.Title, Tries)).Message)))
            : (from path in IO.lift(worker.Queue.Model(record.Submission))
               from doc in models.At(path)
               from outcome in Rendered(scope, doc)
               select outcome)
                | @catch(Recoverable, error => IO.pure<WorkOutcome>(Tries <= worker.Retries
                    ? new WorkOutcome.Retry(worker.Delay, Some(error.Message)) : new WorkOutcome.DeadLetter(error.Message)));

    private IO<WorkOutcome> Rendered(LeaseScope<JsonElement, JsonElement> scope, RhinoDoc doc)
        => (from shown in Scopes.Acquired(_document.SwapIO(_ => Some(doc)), _ => _document.SwapIO(static _ => None).Map(unit))
            from closing in DocumentEvents.Closing.In(doc).Within(_ => _yields.SwapIO(_ => RhinoApp.IsClosing) >> Stopped)
            from job in work.Opened(doc, Job, State)
            from rendered in RhinoApp.IsRunningHeadless ? Batched(scope, doc, job, new WorkProgress<Unit>(record.Frames))
                : Progresses.Metered<Unit>(new ProgressScope.AllDocuments(), record.Title, record.Frames, meter => Batched(scope, doc, job, meter))
            from finished in work.Closed(doc, Job, State)
            select (WorkOutcome)new WorkOutcome.Complete()).Bracket()
            | @catch(error => error.Is(Errors.Cancelled) && _yields.Value, static _ => IO.pure(Yielded))
            | @catch(Recoverable, error => Failed(scope, error));

    private IO<WorkOutcome> Failed(LeaseScope<JsonElement, JsonElement> scope, Error error)
        => Save(scope, held => held with { Progress = held.Progress with { PriorFailure = Some(error.Message) }, Frame = None }).Bind(_ => (worker.Failure, Tries <= worker.Failure.Retries) switch {
            (JobFailure.Last, true) => IO.pure<WorkOutcome>(new WorkOutcome.Retry(worker.Delay, Some(error.Message))),
            (JobFailure.Stop, _) => worker.Queue.Read(store, worker.Works).Bind(reading => reading.Submitted(record.Submission).Filter(job => job.Id != lease.Id && !job.Ended)
                .IterM(job => store.Run(Work.Release(worker.Queue.Name, job.Id, new ReleaseAction.Cancel())).Map(unit))).Map<WorkOutcome>(_ => new WorkOutcome.DeadLetter(error.Message)),
            (JobFailure.Last or JobFailure.Skip, _) => IO.pure<WorkOutcome>(new WorkOutcome.DeadLetter(error.Message)),
        });

    // --- [FRAMES]

    private IO<Unit> Batched(LeaseScope<JsonElement, JsonElement> scope, RhinoDoc doc, BatchJob job, WorkProgress<Unit> meter)
        => from tiles in IO.lift(worker.Queue.Tiles(lease.Id))
           let batch = new RenderBatch([job with { Id = lease.Id.To(), Kept = job.Kept || Some(tiles) }]) {
               Clock = worker.Clock,
               Failure = new JobFailure.Stop { Retries = worker.Failure is JobFailure.Last ? 0 : worker.Failure.Retries },
           }
           from rendered in Monad.recur(unit, _ => _checkpoint.ValueIO
               .Bind(held => batch.Run(doc, happened => Observed(scope, meter, happened), Some(new BatchProgress([held.Progress]))))
               .Map(static _ => Next.Done<Unit, Unit>(unit))
               | @catch(error => error.Is(Errors.Cancelled) && Paused, _ => Released(scope).Map(static _ => Next.Loop<Unit, Unit>(unit)))).As()
           select rendered;

    private IO<Unit> Observed(LeaseScope<JsonElement, JsonElement> scope, WorkProgress<Unit> meter, BatchEvent happened)
        => happened switch {
            BatchEvent.Rendering { Frame: var frame } =>
                from released in Released(scope)
                from now in worker.Queue.Now
                from held in Save(scope, checkpoint => checkpoint with { Frame = Some(new FrameUnderWay(frame.Number.IfNone(SequenceNumber.MinValue), now)) })
                from shown in IO.lift(() => meter.Report((held.Progress.Receipts.Count, record.Title))).OnMainThread
                select unit,
            BatchEvent.Progressed { Progress.Jobs: [var progress] } => Save(scope, held => progress.Receipts.Count > held.Progress.Receipts.Count
                ? held with { Progress = progress, Frame = None, Attempt = lease.Attempt } : held with { Progress = progress }).Map(unit),
            BatchEvent.Saved saved => worker.Report(new QueueEvent.Saved(Job, saved.Timing)) >> Yielding(_checkpoint.Value.Progress.Receipts.Count),
            BatchEvent.Progressed or BatchEvent.Deferred or BatchEvent.Skipped => unitIO,
        };

    private IO<Unit> Yielding(int saved)
        => saved >= record.Frames ? unitIO :
            from now in worker.Queue.Now
            from open in store.Run(Work.Inspect(worker.Queue.Name, new WorkFilter(Statuses: [WorkStatus.Ready, WorkStatus.Leased])))
            let priority = open.Find(row => row.Id == lease.Id).Map(static row => row.Priority).IfNone(0)
            let waiting = open.Filter(row => row.Status is WorkStatus.Ready && row.VisibleAt <= now && !passed.Contains(row.Id)).Strict()
            let leads = worker.Lead > 0 && saved >= worker.Lead
            from yielded in when(waiting.Exists(row => row.Priority > priority
                    || (leads && row.Priority == priority && !row.HasCheckpoint && worker.Partitions.Contains(row.Partition))),
                _yields.SwapIO(static _ => true) >> IO.fail<Unit>(Errors.Cancelled)).As()
            from told in when(leads && saved == worker.Lead, Forecast).As()
            select unit;

    private IO<Unit> Forecast
        => worker.Queue.Read(store, worker.Works).Bind(reading => when(reading.Submitted(record.Submission).ForAll(static job => job.Ended || job.Started.IsSome),
            reading.Find(lease.Id).Traverse(job => worker.Report(new QueueEvent.Forecast(job, reading))).As().Map(unit)).As());

    // --- [CHECKPOINTS]

    private KeptState State => new(_checkpoint.ValueIO.Map(static held => held.Kept),
        change => IO.lift(() => change(_checkpoint.Value.Kept)).Bind(next => _checkpoint.SwapIO(held => held with { Kept = Some(next) })).Map(unit));

    private IO<JobCheckpoint> Save(LeaseScope<JsonElement, JsonElement> scope, Func<JobCheckpoint, JobCheckpoint> change)
        => (from turn in Scopes.Acquired(IO.liftAsync(env => _saving.WaitAsync(env.Token).ToUnit()), _ => IO.lift(() => ignore(_saving.Release())))
            from next in _checkpoint.SwapIO(change)
            from saved in scope.Checkpoint(RenderQueue.Encoded(next))
            from told in Signalled
            select next).Bracket();
}
