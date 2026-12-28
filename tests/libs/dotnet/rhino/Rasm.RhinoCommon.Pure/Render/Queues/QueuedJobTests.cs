using System.Text.Json;
using Microsoft.Extensions.Time.Testing;
using NodaTime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.Queues;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Render.Queues;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class QueueReadingTests(Fixtures fixtures) {
    private static readonly WorkerId s_studio = new("studio", 1, Instant.FromUnixTimeSeconds(1));
    private static readonly NodaTime.Duration s_minute = NodaTime.Duration.FromMinutes(1);
    private static readonly RenderProgram<int, int> s_study = new("Study", 2, RhinoJson.Info<int>(), RhinoJson.Info<int>(), static (_, _) => IO.fail<JobPlan>(Errors.Cancelled)) { Oldest = 1 };

    private readonly FakeTimeProvider _clock = new();

    [Fact]
    public async Task EachJobStatesWhatItWaitsForAndEndsWhenTheWorkBeforeItAllows() {
        RenderQueue queue = await QueueAsync();
        Instant start = _clock.GetCurrentInstant();
        Guid film = await AddedAsync(queue, "Study", 1, frames: 4);
        Lease<JsonElement, JsonElement> lease = await LeasedAsync(queue, 1, s_minute * 10);
        FrameTiming timing = new(NodaTime.Duration.FromSeconds(10), NodaTime.Duration.FromSeconds(45), NodaTime.Duration.FromSeconds(5));
        _ = await RunAsync(queue.Use(store => store.Run(lease.Checkpoint(RenderQueue.Encoded(new JobProgress(start, [new FrameReceipt(Some(SequenceNumber.MinValue), Some(timing))]))))));
        Guid plan = await AddedAsync(queue, "Study", 2, frames: 2, weight: 2d);
        Guid urgent = await AddedAsync(queue, "Study", 2, frames: 1);
        Guid night = await AddedAsync(queue, "Study", 2, frames: 1, delay: NodaTime.Duration.FromHours(1));
        Guid foreign = await AddedAsync(queue, "Survey", 7, frames: 1);
        Assert.True(await RunAsync(queue.MoveToFront(urgent)));

        QueueReading reading = await RunAsync(queue.Read(s_study));

        Assert.Equal<(JobState, Option<Instant>, Option<Instant>)>([
            (new JobState.Rendering(s_studio), None, Some(start + s_minute * 3)),
            (new JobState.Waiting(new JobWait.Turn([film])), Some(start + s_minute * 3), Some(start + s_minute * 4)),
            (new JobState.Waiting(new JobWait.Turn([film, urgent])), Some(start + s_minute * 4), Some(start + s_minute * 8)),
            (new JobState.Waiting(new JobWait.Start(start + s_minute * 60)), Some(start + s_minute * 60), Some(start + s_minute * 61)),
            (new JobState.Waiting(new JobWait.Program("Survey", 7)), None, None),
        ], Seq(film, urgent, plan, night, foreign).Choose(reading.Find).Map(static job => (job.State, job.Starts, job.Finishes)));
    }

    [Fact]
    public async Task AMachineThatFallsSilentHoldsItsJobUntilItsTimeRunsOutAndThenGivesItBack() {
        RenderQueue queue = await QueueAsync();
        Instant end = _clock.GetCurrentInstant() + s_minute;
        _ = await AddedAsync(queue, "Study", 2, frames: 1);
        _ = await LeasedAsync(queue, 2, s_minute);

        Assert.Equal(new JobState.Rendering(s_studio), await AfterAsync(29));
        Assert.Equal(new JobState.Waiting(new JobWait.Machine("studio", end)), await AfterAsync(2));
        Assert.Equal(new JobState.Waiting(new JobWait.Turn([])), await AfterAsync(29));

        async Task<JobState> AfterAsync(int seconds) {
            _clock.Advance(TimeSpan.FromSeconds(seconds));
            return Assert.Single((await RunAsync(queue.Read(s_study))).Jobs).State;
        }
    }

    [Fact]
    public async Task AJobWrittenInAFormThisVersionCannotReadIsNamedAndHidesNoOther() {
        RenderQueue queue = await QueueAsync();
        Guid known = await AddedAsync(queue, "Study", 2, frames: 1);
        string partition = RenderProgram.Partition("Study", 9);
        Guid other = (await RunAsync(queue.Use(store => store.Run(Work.Enqueue(queue.Name, partition, RenderQueue.Encoded(new { Views = 3 }), RenderQueue.Codec, 1))))).Value.To();

        QueueReading reading = await RunAsync(queue.Read(s_study));

        Assert.Equal([known], reading.Jobs.Map(static job => job.Id));
        Assert.Equal([(other, partition)], reading.Unreadable.Map(static row => (row.Id, row.Written)));
        Assert.True(await RunAsync(queue.Cancel(other)));
    }

    // --- [FIXTURES]

    private static Task<T> RunAsync<T>(IO<T> effect) => effect.RunAsync(TestContext.Current.CancellationToken).AsTask();

    private async Task<RenderQueue> QueueAsync() {
        FolderPath folder = FolderPath.From((await fixtures.TakeAsync(Fixtures.Folder)).FullName).ThrowIfFail();
        return new RenderQueue(new FolderAddress(folder), folder, IO.lift(_clock.GetCurrentInstant));
    }

    private static async Task<Guid> AddedAsync(RenderQueue queue, string program, int version, int frames, double weight = 1d, Option<NodaTime.Duration> delay = default) {
        QueuedJob job = new(program, version, program, frames, s_study.Work.Encode(frames).ThrowIfFail()) { Weight = weight };
        return (await RunAsync(queue.Use(store => store.Run(
            Work.Enqueue(queue.Name, RenderProgram.Partition(program, version), RenderQueue.Encoded(job), RenderQueue.Codec, int.MaxValue, delay: delay))))).Value.To();
    }

    private static async Task<Lease<JsonElement, JsonElement>> LeasedAsync(RenderQueue queue, int version, NodaTime.Duration length)
        => Assert.Single(await RunAsync(queue.Use(store => store.Run(
            Work.Lease(queue.Name, s_studio, length, RenderQueue.Codec, RenderQueue.Codec, partition: Some(RenderProgram.Partition("Study", version)))))));
}
