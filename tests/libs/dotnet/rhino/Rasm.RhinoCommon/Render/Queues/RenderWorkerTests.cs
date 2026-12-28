using NodaTime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Queues;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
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
        RenderWork<string, int> study = Study((view, frame) => drawn.SwapIO(rows => rows.Add((view, frame))).Map(unit));
        WorkerId laptop = new("laptop", 1, Instant.FromUnixTimeSeconds(1));

        Seq<WorkId> ids = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            queue.Submit(doc, study, new("film", 3, "film"), new("garden", 1, "garden"), new("dropped", 1, "dropped"), new("urgent", 1, "urgent"))));
        QueueReading reading = await RhinoHost.RunAsync(
            from leases in queue.Use(store => store.Run(Work.Lease(queue.Name, laptop, s_minute, RenderQueue.Codec, RenderQueue.Codec)))
            from kept in IO.lift(study.Kept.Encode(1))
            from saved in queue.Use(store => store.Run(leases[0].Checkpoint(RenderQueue.Encoded(new JobCheckpoint(clock.Value,
                new JobProgress(ids[0].To(), [new FrameReceipt(Some(SequenceNumber.MinValue), None)])) { Attempt = 1, Kept = Some(kept) }))))
            from moved in queue.MoveToFront(ids[3])
            from cancelled in queue.Cancel(ids[2])
            from asleep in clock.SwapIO(static at => at + s_minute)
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
        RenderWork<string, int> study = Study((view, _) => tried.SwapIO(rows => rows.Add(view))
            .Bind(_ => view is "broken" ? IO.fail<Unit>(Fault.Of(RhinoReason.Missing, view)) : unitIO));

        Seq<WorkId> ids = await RhinoHost.RunAsync(RhinoHost.Headless(doc => queue.Submit(doc, study, new("broken", 1, "broken"), new("sound", 1, "sound"))));
        QueueReading reading = await RhinoHost.RunAsync(Worker(queue, study).Run >> queue.Read(study));

        Assert.Equal(Seq("broken", "sound", "broken"), tried.Value);
        JobState.Failed failed = Assert.IsType<JobState.Failed>(Assert.Single(reading.Jobs, job => job.Id == ids[0]).State);
        Assert.Equal(Fault.Of(RhinoReason.Missing, "broken").Message, failed.Reason);
        Assert.IsType<JobState.Finished>(Assert.Single(reading.Jobs, job => job.Id == ids[1]).State);
    }

    // --- [FIXTURES]

    private async Task<FolderPath> FolderAsync() => FolderPath.From((await fixtures.TakeAsync(Fixtures.Folder)).FullName).ThrowIfFail();

    private static RenderWorker Worker(RenderQueue queue, RenderWork work)
        => new(queue, [work]) {
            Clock = TimeProvider.System, Interval = NodaTime.Duration.FromMilliseconds(10), Delay = NodaTime.Duration.FromMilliseconds(1),
            Open = static path => new DocumentSource.Read(path),
        };

    private static RenderWork<string, int> Study(Func<string, int, IO<Unit>> draw)
        => new("Study", 1, DictionaryCodec.Info<string>(), DictionaryCodec.Info<int>(), (_, turn) =>
            IO.lift(toSeq(Range(0, turn.Job.Frames)).Traverse(static index => SequenceNumber.From(index)).As()).Map(numbers =>
                new BatchJob(turn.Job.Id.To(), new RenderJob(), None, static (_, _) => IO.pure(Seq<StagedFile>())) {
                    Frames = numbers.Map(static number => new JobFrame(Some(number), None)).Strict(),
                    RecoverFiles = frame => draw(turn.Work, frame.Number.IfNone(SequenceNumber.MinValue).To())
                        .Bind(_ => turn.Keep(static kept => kept.IfNone(0) + 1)).Map(static _ => Some(Seq<StagedFile>())),
                }));
}
