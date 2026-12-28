using NodaTime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Queues;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.Queues;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RenderWorkerTests(Fixtures fixtures) {
    private static readonly NodaTime.Duration s_minute = NodaTime.Duration.FromMinutes(1);
    private static readonly WorkerId s_laptop = new("laptop", 1, Instant.FromUnixTimeSeconds(1));
    private static readonly JobPlan s_plan = new(new RenderJob(), None, static (_, _) => IO.pure(Seq<StagedFile>()));

    [Fact]
    public async Task ASilentMachinesSavedFrameIsKeptAndTheRestFollowTheOrderPeopleGave() {
        FolderPath folder = await FolderAsync();
        Atom<Instant> clock = Atom(Instant.FromUtc(2026, 12, 27, 22, 0));
        Atom<Seq<(string View, int Frame)>> drawn = Atom(Seq<(string View, int Frame)>());
        RenderQueue queue = new(new FolderAddress(folder), folder, clock.ValueIO);
        RenderProgram<string, int> study = Study((view, frame) => drawn.SwapIO(rows => rows.Add((view, frame))).Map(unit));

        Seq<Guid> ids = await SubmittedAsync(queue, study, ("film", 3), ("garden", 1), ("dropped", 1), ("urgent", 1));
        Seq<QueuedJob> jobs = await RhinoHost.RunAsync(
            from kept in IO.lift(study.Kept.Encode(1))
            from asleep in Interrupted(queue, clock, job => job with { Rendered = [new QueuedFrame(SequenceNumber.MinValue, s_laptop, clock.Value)], Attempt = 1, Kept = Some(kept) })
            from moved in queue.MoveToFront(ids[3])
            from cancelled in queue.Cancel(ids[2])
            from worked in Worker(queue, study).Run
            from read in queue.Read(study)
            select read);

        Assert.Equal([("urgent", 0), ("garden", 0), ("film", 1), ("film", 2)], drawn.Value);
        Assert.Equal([typeof(JobState.Finished), typeof(JobState.Finished), typeof(JobState.Cancelled), typeof(JobState.Finished)],
            ids.Map(id => Assert.Single(jobs, job => job.Id == id).State.GetType()));
        QueuedJob film = Assert.Single(jobs, job => job.Id == ids[0]);
        Assert.Equal(Some(3), study.Read(film).ThrowIfFail().Kept);
        Assert.Equal([(0, true), (1, false), (2, false)], film.Rendered.Map(static frame => (frame.Number.To(), frame.By == s_laptop)));
        Assert.NotEmpty(Directory.EnumerateFiles(folder.To(), "*.3dm", SearchOption.AllDirectories));

        _ = await RhinoHost.RunAsync(queue.Clear());
        Assert.Empty(Directory.EnumerateFiles(folder.To(), "*.3dm", SearchOption.AllDirectories));
        Assert.Empty(await RhinoHost.RunAsync(queue.Read(study)));
    }

    [Fact]
    public async Task AViewThatFailsWaitsBehindTheOthersAndIsGivenUpAfterItsLastTry() {
        RenderQueue queue = RenderQueue.In(await FolderAsync());
        Atom<Seq<string>> tried = Atom(Seq<string>());
        RenderProgram<string, int> study = Study((view, _) => tried.SwapIO(rows => rows.Add(view))
            .Bind(_ => view is "broken" ? IO.fail<Unit>(Fault.Of(RhinoReason.Missing, view)) : unitIO));

        Seq<Guid> ids = await SubmittedAsync(queue, study, ("broken", 1), ("sound", 1));
        Seq<QueuedJob> jobs = await RhinoHost.RunAsync(Worker(queue, study).Run >> queue.Read(study));

        Assert.Equal(["broken", "sound", "broken"], tried.Value);
        Assert.Equal(Fault.Of(RhinoReason.Missing, "broken").Message, Assert.IsType<JobState.Failed>(Assert.Single(jobs, job => job.Id == ids[0]).State).Reason);
        _ = Assert.IsType<JobState.Finished>(Assert.Single(jobs, job => job.Id == ids[1]).State);
    }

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

        StageManifest pending = await new FolderAddress(saved).Use(IO.pure(Instant.FromUnixTimeSeconds(1)), store =>
            from stage in store.Run(StagedSet.Prepare(Guid.NewGuid(), nameof(StagedFile), [(Name, Name)]))
            from written in IO.lift(() => File.WriteAllBytes(Path.Join(saved.To(), stage.Entries[0].StagedKey), payload))
            from manifest in sealedBefore ? store.Run(stage.Seal(DigestKind.Xxh128)) : IO.pure(stage)
            select manifest).RunAsync(TestContext.Current.CancellationToken);
        _ = await SubmittedAsync(queue, program, ("study", 2));
        _ = await RhinoHost.RunAsync(Interrupted(queue, clock, job => job with {
            Attempt = 1,
            Destination = Some(new OutputAddress(saved, output.Stem.Of(None).ThrowIfFail())),
            Pending = Some(new StagedFrame(Some(SequenceNumber.MinValue), output.Mode, pending)),
        }) >> (Worker(queue, program) with { Failure = JobFailure.Skip, Report = Refusing(begun) }).Run);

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
    public async Task CancellingTheCallRestoresRedrawAndStartsNoOtherView() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Atom<int> begun = Atom(0);
        using CancellationTokenSource stop = new();
        bool enabled = await RhinoHost.RunAsync(IO.lift(() => doc.Views.RedrawEnabled).OnMainThread);

        Exception? stopped = await Record.ExceptionAsync(() => RenderWorker.Render(doc, TimeProvider.System, [("first", s_plan), ("second", s_plan)], worker => worker with {
            Failure = JobFailure.Skip,
            FrameRetries = 2,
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

    private static IO<Unit> Interrupted(RenderQueue queue, Atom<Instant> clock, Func<QueuedJob, QueuedJob> change)
        => from leases in queue.Use(store => store.Run(Work.Lease(queue.Name, s_laptop, s_minute, RenderQueue.Codec, RenderQueue.Codec)))
           from job in IO.lift(RenderQueue.Decoded(leases[0].Id, leases[0].Data, leases[0].Resume))
           from saved in queue.Use(store => store.Run(leases[0].Checkpoint(RenderQueue.Encoded(change(job)))))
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

    private static RenderProgram<string, int> Program(Func<RenderTurn<string, int>, JobPlan> plan)
        => new("Study", 1, (_, turn) => IO.pure(plan(turn)));

    private static RenderProgram<string, int> Study(Func<string, int, IO<Unit>> draw)
        => Program(turn => s_plan with {
            Frames = Numbered(turn.Job.Frames),
            RecoverFiles = frame => (draw(turn.Work, frame.Number.IfNone(SequenceNumber.MinValue).To()) >> turn.Keep(static kept => kept.IfNone(0) + 1)).Map(static _ => Some(Seq<StagedFile>())),
        });
}
