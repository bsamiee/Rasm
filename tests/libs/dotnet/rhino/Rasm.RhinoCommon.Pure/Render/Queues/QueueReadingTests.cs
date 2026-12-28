using System.Text.Json;
using Microsoft.Extensions.Time.Testing;
using NodaTime;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Queues;
using Rasm.Storage;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Render.Queues;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class QueueReadingTests(Fixtures fixtures) {
    private static readonly WorkerId s_studio = new("studio", 1, Instant.FromUnixTimeSeconds(1));
    private static readonly WorkerId s_laptop = new("laptop", 1, Instant.FromUnixTimeSeconds(1));
    private static readonly NodaTime.Duration s_minute = NodaTime.Duration.FromMinutes(1);

    private static readonly RenderWork<int, int> s_study = new("Study", 2, DictionaryCodec.Info<int>(), DictionaryCodec.Info<int>(), static (_, _) => IO.fail<BatchJob>(Errors.Cancelled)) { Oldest = 1 };

    private readonly FakeTimeProvider _clock = new();

    private IO<Instant> Now => IO.lift(_clock.GetCurrentInstant);

    [Fact]
    public async Task EachJobStatesWhatItWaitsForAndEndsWhenTheWorkBeforeItAllows() {
        CancellationToken token = TestContext.Current.CancellationToken;
        RenderQueue queue = await QueueAsync();
        Instant start = _clock.GetCurrentInstant();
        WorkId film = await AddedAsync(queue, "Study", 1, frames: 4);
        Lease<JsonElement, JsonElement> lease = await LeasedAsync(queue, s_studio, "Study", 1, s_minute * 10);
        FrameTiming timing = new(NodaTime.Duration.FromSeconds(10), NodaTime.Duration.FromSeconds(45), NodaTime.Duration.FromSeconds(5));
        _ = await queue.Use(store => store.Run(lease.Checkpoint(RenderQueue.Encoded(new JobCheckpoint(start,
            new JobProgress(film.To(), [new FrameReceipt(Some(SequenceNumber.MinValue), Some(timing))])))))).RunAsync(token);
        WorkId plan = await AddedAsync(queue, "Study", 2, frames: 2, weight: 2d);
        WorkId urgent = await AddedAsync(queue, "Study", 2, frames: 1);
        WorkId night = await AddedAsync(queue, "Study", 2, frames: 1, delay: NodaTime.Duration.FromHours(1));
        WorkId foreign = await AddedAsync(queue, "Survey", 7, frames: 1);
        Assert.True(await queue.MoveToFront(urgent).RunAsync(token));

        QueueReading reading = await queue.Read(s_study).RunAsync(token);

        Assert.Equal(new JobState.Rendering(s_studio), State(reading, film));
        Assert.Equal((None, Some(start + s_minute * 3)), Times(reading, film));
        Assert.Equal(new JobState.Waiting(new JobWait.Turn([film])), State(reading, urgent));
        Assert.Equal((Some(start + s_minute * 3), Some(start + s_minute * 4)), Times(reading, urgent));
        Assert.Equal(new JobState.Waiting(new JobWait.Turn([film, urgent])), State(reading, plan));
        Assert.Equal((Some(start + s_minute * 4), Some(start + s_minute * 8)), Times(reading, plan));
        Assert.Equal(new JobState.Waiting(new JobWait.Start(start + s_minute * 60)), State(reading, night));
        Assert.Equal((Some(start + s_minute * 60), Some(start + s_minute * 61)), Times(reading, night));
        Assert.Equal(new JobState.Waiting(new JobWait.Program("Survey", 7)), State(reading, foreign));
        Assert.Equal((None, None), Times(reading, foreign));
    }

    [Fact]
    public async Task AMachineThatFallsSilentHoldsItsJobUntilItsTimeRunsOutAndThenGivesItBack() {
        CancellationToken token = TestContext.Current.CancellationToken;
        RenderQueue queue = await QueueAsync();
        Instant start = _clock.GetCurrentInstant();
        WorkId job = await AddedAsync(queue, "Study", 2, frames: 1);
        _ = await LeasedAsync(queue, s_laptop, "Study", 2, s_minute);
        _clock.Advance(TimeSpan.FromSeconds(29));
        Assert.Equal(new JobState.Rendering(s_laptop), State(await queue.Read(s_study).RunAsync(token), job));
        _clock.Advance(TimeSpan.FromSeconds(2));
        Assert.Equal(new JobState.Waiting(new JobWait.Machine("laptop", start + s_minute)), State(await queue.Read(s_study).RunAsync(token), job));
        _clock.Advance(TimeSpan.FromSeconds(29));
        Assert.Equal(new JobState.Waiting(new JobWait.Turn([])), State(await queue.Read(s_study).RunAsync(token), job));
    }

    [Fact]
    public async Task AJobWrittenInAFormThisVersionCannotReadIsNamedAndHidesNoOther() {
        CancellationToken token = TestContext.Current.CancellationToken;
        RenderQueue queue = await QueueAsync();
        WorkId known = await AddedAsync(queue, "Study", 2, frames: 1);
        WorkId other = (await queue.Use(store => store.Run(Work.Enqueue(queue.Name, RenderWork.Partition("Study", 9),
            RenderQueue.Encoded(new { Views = 3 }), RenderQueue.Codec, 1))).RunAsync(token)).Value;

        QueueReading reading = await queue.Read(s_study).RunAsync(token);

        Assert.Equal(known, Assert.Single(reading.Jobs).Id);
        Assert.Equal((other, RenderWork.Partition("Study", 9)), Assert.Single(reading.Unreadable.Map(static row => (row.Id, row.Written))));
        Assert.True(await queue.Cancel(other).RunAsync(token));
    }

    // --- [FIXTURES]

    private async Task<RenderQueue> QueueAsync() {
        FolderPath folder = FolderPath.From((await fixtures.TakeAsync(Fixtures.Folder)).FullName).ThrowIfFail();
        return new RenderQueue(new FolderAddress(folder), folder, Now);
    }

    private static async Task<WorkId> AddedAsync(RenderQueue queue, string program, int version, int frames, double weight = 1d, Option<NodaTime.Duration> delay = default) {
        JobRecord record = new(Guid.CreateVersion7(), program, version, program, frames, weight, 0u, s_studio, s_study.Work.Encode(frames).ThrowIfFail());
        return (await queue.Use(store => store.Run(Work.Enqueue(queue.Name, RenderWork.Partition(program, version), RenderQueue.Encoded(record), RenderQueue.Codec, int.MaxValue, delay: delay)))
            .RunAsync(TestContext.Current.CancellationToken)).Value;
    }

    private static async Task<Lease<JsonElement, JsonElement>> LeasedAsync(RenderQueue queue, WorkerId worker, string program, int version, NodaTime.Duration length)
        => Assert.Single(await queue.Use(store => store.Run(Work.Lease(queue.Name, worker, length, RenderQueue.Codec, RenderQueue.Codec,
            partition: Some(RenderWork.Partition(program, version))))).RunAsync(TestContext.Current.CancellationToken));

    private static JobState State(QueueReading reading, WorkId id) => Assert.Single(reading.Jobs, job => job.Id == id).State;

    private static (Option<Instant> Starts, Option<Instant> Finishes) Times(QueueReading reading, WorkId id) {
        QueuedJob found = Assert.Single(reading.Jobs, job => job.Id == id);
        return (found.Starts, found.Finishes);
    }
}
