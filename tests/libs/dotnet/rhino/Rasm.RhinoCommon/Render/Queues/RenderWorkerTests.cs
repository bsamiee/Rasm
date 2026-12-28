using NodaTime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Queues;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Traversals;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.Queues;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RenderWorkerTests(Fixtures fixtures) {
    private static readonly NodaTime.Duration s_minute = NodaTime.Duration.FromMinutes(1);

    [Fact]
    public async Task ASilentMachinesSavedFrameIsKeptAndTheRestFollowTheOrderPeopleGave() {
        FolderPath folder = await FolderAsync();
        Atom<Instant> clock = Atom(Instant.FromUtc(2026, 12, 27, 22, 0));
        Atom<Seq<(string View, int Frame)>> drawn = Atom(Seq<(string View, int Frame)>());
        RenderQueue queue = new(new FolderAddress(folder), folder, clock.ValueIO);
        RenderProgram<string, int> study = Study((view, frame) => drawn.SwapIO(rows => rows.Add((view, frame))).Map(unit));

        Seq<Guid> ids = await SubmittedAsync(queue, study, ("film", 3), ("garden", 1), ("dropped", 1), ("urgent", 1));
        QueueReading reading = await RhinoHost.RunAsync(
            from kept in IO.lift(study.Kept.Encode(1))
            from asleep in Interrupted(queue, clock, new JobProgress(clock.Value, [new FrameReceipt(Some(SequenceNumber.MinValue), None)]) { Attempt = 1, Kept = Some(kept) })
            from moved in queue.MoveToFront(ids[3])
            from cancelled in queue.Cancel(ids[2])
            from worked in Worker(queue, study).Run
            from read in queue.Read(study)
            select read);

        Assert.Equal(Seq(("urgent", 0), ("garden", 0), ("film", 1), ("film", 2)), drawn.Value);
        Assert.Equal(Seq(typeof(JobState.Finished), typeof(JobState.Finished), typeof(JobState.Cancelled), typeof(JobState.Finished)),
            ids.Map(id => Assert.Single(reading.Jobs, job => job.Id == id).State.GetType()));
        Assert.Equal(Some(3), study.Read(Assert.Single(reading.Jobs, job => job.Id == ids[0])).ThrowIfFail().Kept);
        Assert.NotEmpty(Directory.EnumerateFiles(folder.To(), "*.3dm", SearchOption.AllDirectories));

        await RhinoHost.RunAsync(queue.Clear());
        Assert.Empty(Directory.EnumerateFiles(folder.To(), "*.3dm", SearchOption.AllDirectories));
        Assert.Empty((await RhinoHost.RunAsync(queue.Read(study))).Jobs);
    }

    [Fact]
    public async Task AViewThatFailsWaitsBehindTheOthersAndIsGivenUpAfterItsLastTry() {
        RenderQueue queue = RenderQueue.In(await FolderAsync());
        Atom<Seq<string>> tried = Atom(Seq<string>());
        RenderProgram<string, int> study = Study((view, _) => tried.SwapIO(rows => rows.Add(view))
            .Bind(_ => view is "broken" ? IO.fail<Unit>(Fault.Of(RhinoReason.Missing, view)) : unitIO));

        Seq<Guid> ids = await SubmittedAsync(queue, study, ("broken", 1), ("sound", 1));
        QueueReading reading = await RhinoHost.RunAsync(Worker(queue, study).Run >> queue.Read(study));

        Assert.Equal(Seq("broken", "sound", "broken"), tried.Value);
        JobState.Failed failed = Assert.IsType<JobState.Failed>(Assert.Single(reading.Jobs, job => job.Id == ids[0]).State);
        Assert.Equal(Fault.Of(RhinoReason.Missing, "broken").Message, failed.Reason);
        Assert.IsType<JobState.Finished>(Assert.Single(reading.Jobs, job => job.Id == ids[1]).State);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task AnInterruptedSaveCountsAsDoneOnlyWhenItsSealedFilesWerePublished(bool sealedBefore) {
        FolderPath saved = await FolderAsync();
        FolderPath folder = await FolderAsync();
        string name = "frame.png";
        string destination = Path.Combine(saved.To(), name);
        byte[] payload = Guid.NewGuid().ToByteArray();
        StageManifest pending = await new FolderAddress(saved).Use(IO.pure(Instant.FromUnixTimeSeconds(1)), store =>
            from stage in store.Run(StagedSet.Prepare(Guid.NewGuid(), nameof(StagedFile), [(name, name)]))
            from written in IO.lift(() => File.WriteAllBytes(Path.Combine(saved.To(), stage.Entries[0].StagedKey), payload))
            from manifest in sealedBefore ? store.Run(stage.Seal(DigestKind.Xxh128)) : IO.pure(stage)
            select manifest).RunAsync(TestContext.Current.CancellationToken);
        FileOutput output = new(new OutputFolder.Absolute(saved), Stem.Validated("frame").ThrowIfFail());
        RenderProgram<string, int> program = Program(new JobPlan(new RenderJob(), output, static (_, _) => IO.pure(Seq<StagedFile>())) { Frames = Numbered(2) });
        Atom<Instant> clock = Atom(Instant.FromUtc(2026, 12, 27, 22, 0));
        RenderQueue queue = new(new FolderAddress(folder), folder, clock.ValueIO);
        Atom<Seq<int>> begun = Atom(Seq<int>());

        _ = await SubmittedAsync(queue, program, ("study", 2));
        await RhinoHost.RunAsync(Interrupted(queue, clock, new JobProgress(clock.Value) {
            Attempt = 1, Destination = Some(new OutputAddress(saved, output.Stem.Of(None).ThrowIfFail())), Pending = Some(new StagedFrame(Some(SequenceNumber.MinValue), output.Mode, pending)),
        }) >> (Worker(queue, program) with { Failure = new JobFailure.Skip(), Report = Refusing(begun) }).Run);

        Assert.False(File.Exists(Path.Combine(saved.To(), pending.Entries[0].StagedKey)));
        Assert.Equal(sealedBefore ? payload : null, File.Exists(destination) ? await File.ReadAllBytesAsync(destination, TestContext.Current.CancellationToken) : null);
        Assert.Equal(sealedBefore ? 1 : 0, Assert.Single(begun.Value));
    }

    [Fact]
    public async Task AFrameThatKeepsFailingGivesUpItsJobAfterTheRetriesAndTheNextJobHasItsOwn() {
        Atom<Seq<int>> begun = Atom(Seq<int>());
        Atom<Seq<(string View, bool Again)>> failed = Atom(Seq<(string View, bool Again)>());
        JobPlan plan = new(new RenderJob(), None, static (_, _) => throw new InvalidOperationException()) { Frames = Numbered(2) };

        QueueReading reading = await RhinoHost.RunAsync(RhinoHost.Headless(doc => RenderWorker.Render(doc, TimeProvider.System, [("first", plan), ("second", plan)], worker => worker with {
            Interval = NodaTime.Duration.FromMilliseconds(10),
            Failure = new JobFailure.Skip { Retries = 1 },
            Report = happened => happened is QueueEvent.Failed refused ? failed.SwapIO(rows => rows.Add((refused.Job.Title, refused.Again))).Map(unit) : Refusing(begun)(happened),
        })));

        Assert.Equal(Seq(0, 0, 0, 0), begun.Value);
        Assert.Equal(Seq(("first", true), ("first", false), ("second", true), ("second", false)), failed.Value);
        Assert.All(reading.Jobs, static job => Assert.True(job is { State: JobState.Failed, Saved: 0 }));
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task CancellingTheCallRestoresRedrawAndStartsNoOtherView() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        JobPlan plan = new(new RenderJob(), None, static (_, _) => IO.pure(Seq<StagedFile>()));
        Atom<int> begun = Atom(0);
        using CancellationTokenSource stop = new();
        bool enabled = await RhinoHost.RunAsync(IO.lift(() => doc.Views.RedrawEnabled).OnMainThread);

        Exception? stopped = await Record.ExceptionAsync(() => RenderWorker.Render(doc, TimeProvider.System, [("first", plan), ("second", plan)], worker => worker with {
            Failure = new JobFailure.Skip { Retries = 2 },
            Report = happened => when(happened is QueueEvent.Rendering, begun.SwapIO(static count => count + 1) >> IO.liftAsync(() => stop.CancelAsync().ToUnit())).As(),
        }).RunAsync(stop.Token).AsTask());

        Assert.NotNull(stopped);
        Assert.Equal(1, begun.Value);
        Assert.Equal(enabled, await RhinoHost.RunAsync(IO.lift(() => doc.Views.RedrawEnabled).OnMainThread));
    }

    // --- [FIXTURES]

    private async Task<FolderPath> FolderAsync() => FolderPath.From((await fixtures.TakeAsync(Fixtures.Folder)).FullName).ThrowIfFail();

    private static async Task<Seq<Guid>> SubmittedAsync(RenderQueue queue, RenderProgram<string, int> program, params Seq<(string Title, int Frames)> views)
        => (await RhinoHost.RunAsync(RhinoHost.Headless(doc => IO.lift(views.Traverse(view => program.Job(view.Title, view.Frames, view.Title)).As()).Bind(jobs => queue.Submit(doc, jobs)))))
            .Map(static job => job.Id);

    private static IO<Unit> Interrupted(RenderQueue queue, Atom<Instant> clock, JobProgress progress)
        => from leases in queue.Use(store => store.Run(Work.Lease(queue.Name, new WorkerId("laptop", 1, Instant.FromUnixTimeSeconds(1)), s_minute, RenderQueue.Codec, RenderQueue.Codec)))
           from saved in queue.Use(store => store.Run(leases[0].Checkpoint(RenderQueue.Encoded(progress))))
           from asleep in clock.SwapIO(static at => at + s_minute)
           select unit;

    private static RenderWorker Worker(RenderQueue queue, RenderProgram program)
        => new(queue, [program]) {
            Clock = TimeProvider.System, Interval = NodaTime.Duration.FromMilliseconds(10), Delay = NodaTime.Duration.FromMilliseconds(1),
            Open = static path => new DocumentSource.Read(path),
        };

    private static Func<QueueEvent, IO<Unit>> Refusing(Atom<Seq<int>> begun)
        => happened => happened is QueueEvent.Rendering { Job.State: JobState.Rendering { Frame: var frame } }
            ? begun.SwapIO(rows => rows + frame.Map(static under => under.Number.To()).ToSeq()) >> IO.fail<Unit>(Fault.Of(RhinoReason.Declined, happened.Job.Title)) : unitIO;

    private static Seq<JobFrame> Numbered(int count) => toSeq(Range(0, count)).Map(static index => new JobFrame(SequenceNumber.From(index).ToOption(), None)).Strict();

    private static RenderProgram<string, int> Program(JobPlan plan) => new("Study", 1, DictionaryCodec.Info<string>(), DictionaryCodec.Info<int>(), (_, _) => IO.pure(plan));

    private static RenderProgram<string, int> Study(Func<string, int, IO<Unit>> draw)
        => new("Study", 1, DictionaryCodec.Info<string>(), DictionaryCodec.Info<int>(), (_, turn) => IO.pure(
            new JobPlan(new RenderJob(), None, static (_, _) => IO.pure(Seq<StagedFile>())) {
                Frames = Numbered(turn.Job.Frames),
                RecoverFiles = frame => draw(turn.Work, frame.Number.IfNone(SequenceNumber.MinValue).To())
                    .Bind(_ => turn.Keep(static kept => kept.IfNone(0) + 1)).Map(static _ => Some(Seq<StagedFile>())),
            }));
}
