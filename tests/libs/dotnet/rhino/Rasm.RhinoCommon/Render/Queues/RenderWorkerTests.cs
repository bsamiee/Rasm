using System.Drawing;
using System.Text.Json;
using NodaTime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Queues;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Traversals;
using Rhino;
using Rhino.Render;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.Queues;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RenderWorkerTests(Fixtures fixtures) {
    private static readonly NodaTime.Duration s_minute = NodaTime.Duration.FromMinutes(1);
    private static readonly JobPlan s_plan = new(new RenderJob(), None, static (_, _) => IO.pure(Seq<StagedFile>()));

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task AnInterruptedSaveCountsAsDoneOnlyWhenItsSealedFilesWerePublished(bool sealedBefore) {
        const string Name = "frame.png";
        FolderPath folder = await FolderAsync();
        FolderPath saved = await FolderAsync();
        string destination = Path.Join(saved.To(), Name);
        byte[] payload = [7, 1, 9, 0, 4];
        FileOutput output = new(new OutputFolder.Absolute(saved), Stem.Validated("frame").ThrowIfFail());
        RenderProgram<string, int> program = Program(_ => s_plan with { Output = Some(output), Frames = Numbered(2) });
        Atom<Instant> clock = Atom(Instant.FromUtc(2026, 12, 27, 22, 0));
        RenderQueue queue = new(new FolderAddress(folder), folder, clock.ValueIO);
        Atom<Seq<int>> begun = Atom(Seq<int>());

        StagedSet pending = await new FolderAddress(saved).Use(IO.pure(Instant.FromUnixTimeSeconds(1)), store =>
            from stage in store.Run(StagedSet.Prepare(Guid.NewGuid(), nameof(StagedFile), [(Name, Name)]))
            from written in IO.lift(() => File.WriteAllBytes(Path.Join(saved.To(), stage.Entries[0].StagedKey), payload))
            from manifest in sealedBefore ? store.Run(stage.Seal(DigestKind.Xxh128)) : IO.pure(stage)
            select manifest).RunAsync(TestContext.Current.CancellationToken);
        _ = await SubmittedAsync(queue, program, ("study", 2));
        _ = await RhinoHost.RunAsync(
            from leases in Leased(queue)
            from job in IO.lift(RenderQueue.Decoded(leases[0].Id, leases[0].Data, leases[0].Resume))
            from held in queue.Use(store => store.Run(leases[0].Checkpoint(RenderQueue.Encoded(job with {
                Attempt = 1,
                Destination = Some(new OutputAddress(saved, output.Stem.Of(None).ThrowIfFail())),
                Pending = Some(new StagedFrame(Some(SequenceNumber.MinValue), output.Mode, pending)),
            }))))
            from silent in clock.SwapIO(static at => at + s_minute)
            from worked in (Worker(queue, program) with { Failure = JobFailure.Skip, Report = Refusing(begun) }).Run
            select worked);

        Assert.False(File.Exists(Path.Join(saved.To(), pending.Entries[0].StagedKey)));
        Assert.Equal(sealedBefore ? payload : null, File.Exists(destination) ? await File.ReadAllBytesAsync(destination, TestContext.Current.CancellationToken) : null);
        Assert.Equal(sealedBefore ? 1 : 0, Assert.Single(begun.Value));
    }

    [Fact]
    public async Task AFrameThatKeepsFailingGivesUpItsJobAfterTheRetriesAndTheNextJobHasItsOwn() {
        Atom<Seq<int>> begun = Atom(Seq<int>());
        Atom<Seq<(string View, bool Again)>> failed = Atom(Seq<(string View, bool Again)>());
        JobPlan plan = s_plan with { Files = static (_, _) => throw new InvalidOperationException(), Frames = Numbered(2) };

        Seq<QueuedJob> jobs = await RhinoHost.RunAsync(RhinoHost.Headless(doc => RenderWorker.Render(doc, TimeProvider.System, [("first", plan), ("second", plan)], worker => worker with {
            Interval = NodaTime.Duration.FromMilliseconds(10),
            Failure = JobFailure.Skip,
            FrameRetries = 1,
            Report = happened => happened is QueueEvent.Failed refused ? failed.SwapIO(rows => rows.Add((refused.Job.Title, refused.Again))).Map(unit) : Refusing(begun)(happened),
        })));

        Assert.Equal([0, 0, 0, 0], begun.Value);
        Assert.Equal([("first", true), ("first", false), ("second", true), ("second", false)], failed.Value);
        Assert.All(jobs, static job => Assert.True(job is { State: JobState.Failed, Saved: 0 }));
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AFrameWhoseFilesReadTheNextOneWaitsForItAndEachIsRenderedOnce() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Atom<Seq<int>> drawn = Atom(Seq<int>());
        JobPlan plan = s_plan with {
            Job = new RenderJob { Size = new RenderSize(new Size(96, 64)), Closes = true },
            Frames = Numbered(3),
            Files = (frame, _) => drawn.SwapIO(rows => rows.Add(frame.Position.To())) >> Graded(frame),
            RecoverFiles = frame => drawn.ValueIO.Bind(held => held.Exists(number => number == frame.Position.To()) ? Graded(frame).Map(Some) : IO.pure(Option<Seq<StagedFile>>.None)),
        };

        Seq<QueuedJob> jobs = await RhinoHost.RunAsync(RhinoHost.Native(
            from disabled in Scopes.Changed(SupportOptions.AutoSaveRenderings, SupportOptions.SetAutoSaveRenderings, value: false)
            from sphere in IO.lift(() => doc.Objects.AddSphere(new Sphere(Point3d.Origin, 5)))
            from rendered in RenderWorker.Render(doc, TimeProvider.System, [("film", plan)])
            select rendered));

        Assert.Equal([0, 1, 2], drawn.Value);
        Assert.Equal([0, 1, 2], Assert.Single(jobs).Rendered.Map(static frame => frame.Number.To()));

        IO<Seq<StagedFile>> Graded(JobFrame frame)
            => from held in drawn.ValueIO
               let next = frame.Position.To() + 1
               from read in IO.lift(Fault.Unless(next is 3 || held.Exists(number => number == next), RhinoReason.Missing, (nameof(FrameSequence), SequenceNumber.From(next).ThrowIfFail())))
               select Seq<StagedFile>();
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task CancellingTheCallRestoresRedrawAndStartsNoOtherView() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Atom<int> begun = Atom(0);
        using CancellationTokenSource stop = new();
        bool enabled = await RhinoHost.RunAsync(IO.lift(() => doc.Views.RedrawEnabled).OnMainThread);

        Exception stopped = await Assert.ThrowsAnyAsync<Exception>(() => RenderWorker.Render(doc, TimeProvider.System, [("first", s_plan), ("second", s_plan)], worker => worker with {
            Failure = JobFailure.Skip,
            FrameRetries = 2,
            Report = happened => when(happened is QueueEvent.Rendering, begun.SwapIO(static count => count + 1).Map(unit) >> IO.liftAsync(() => stop.CancelAsync().ToUnit())).As(),
        }).RunAsync(stop.Token).AsTask());

        Assert.True(Error.New(stopped).Is(Errors.Cancelled));
        Assert.Equal(1, begun.Value);
        Assert.Equal(enabled, await RhinoHost.RunAsync(IO.lift(() => doc.Views.RedrawEnabled).OnMainThread));
    }

    [Fact]
    public async Task AJobAnotherMachineTookIsNeitherSavedNorDrawnAgainHere() {
        FolderPath folder = await FolderAsync();
        Atom<Instant> clock = Atom(Instant.FromUtc(2026, 12, 27, 22, 0));
        RenderQueue queue = new(new FolderAddress(folder), folder, clock.ValueIO);
        Atom<Seq<int>> drawn = Atom(Seq<int>());
        TaskCompletionSource<Seq<Lease<JsonElement, JsonElement>>> taken = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Atom<Seq<Error>> refused = Atom(Seq<Error>());
        RenderProgram<string, int> program = Program(_ => s_plan with {
            Frames = Numbered(2),
            RecoverFiles = frame =>
                from noted in drawn.SwapIO(rows => rows + frame.Number.Map(static number => number.To()).ToSeq())
                from silent in clock.SwapIO(static at => at + s_minute)
                from leases in Leased(queue)
                from held in IO.lift(() => taken.SetResult(leases))
                select Some(Seq<StagedFile>()),
        });

        _ = await SubmittedAsync(queue, program, ("film", 2));
        Seq<QueuedJob> jobs = await RhinoHost.RunAsync((Worker(queue, program) with {
            Interval = NodaTime.Duration.FromSeconds(20),
            Report = happened => happened is QueueEvent.Failed lost
                ? refused.SwapIO(rows => rows.Add(lost.Reason)).Map(unit) >> IO.liftAsync(environment => taken.Task.WaitAsync(environment.Token))
                    .Bind(leases => leases.IterM(lease => queue.Use(store => store.Run(lease.Finish(WorkOutcome.Complete))).Map(unit)))
                : unitIO,
        }).Run >> queue.Read(program));

        Assert.Equal([0], drawn.Value);
        Assert.True(Assert.Single(refused.Value).HasReason(StorageReason.Fenced));
        Assert.Empty(Assert.Single(jobs).Rendered);
    }

    // --- [FIXTURES]

    private async Task<FolderPath> FolderAsync() => FolderPath.From((await fixtures.TakeAsync(Fixtures.Folder)).FullName).ThrowIfFail();

    private static async Task<Seq<Guid>> SubmittedAsync(RenderQueue queue, RenderProgram<string, int> program, params Seq<(string Title, int Frames)> views)
        => (await RhinoHost.RunAsync(RhinoHost.Headless(doc => IO.lift(views.Traverse(view => program.Job(view.Title, view.Frames, view.Title)).As()).Bind(jobs => queue.Submit(doc, jobs)))))
            .Map(static job => job.Id);

    private static IO<Seq<Lease<JsonElement, JsonElement>>> Leased(RenderQueue queue)
        => queue.Use(store => store.Run(Work.Lease(queue.Name, new WorkerId("laptop", 1, Instant.FromUnixTimeSeconds(1)), s_minute, RenderQueue.Codec, RenderQueue.Codec)));

    private static RenderWorker Worker(RenderQueue queue, RenderProgram program)
        => new(queue, [program]) {
            Clock = TimeProvider.System, Interval = NodaTime.Duration.FromMilliseconds(10), Delay = NodaTime.Duration.FromMilliseconds(1),
            Open = static path => new DocumentSource.Read(path),
        };

    private static Func<QueueEvent, IO<Unit>> Refusing(Atom<Seq<int>> begun)
        => happened => happened is QueueEvent.Rendering { Job.State: JobState.Rendering { Frame: var frame } }
            ? begun.SwapIO(rows => rows + frame.Map(static under => under.Number.To()).ToSeq()).Map(unit) >> IO.fail<Unit>(Fault.Of(RhinoReason.Declined, happened.Job.Title)) : unitIO;

    private static Seq<JobFrame> Numbered(int count) => toSeq(Range(0, count)).Map(static index => new JobFrame(SequenceNumber.From(index).ToOption(), None)).Strict();

    private static RenderProgram<string, int> Program(Func<RenderTurn<string, int>, JobPlan> plan)
        => new("Study", 1, (_, turn) => IO.pure(plan(turn)));
}
