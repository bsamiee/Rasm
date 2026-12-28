using System.Text.Json;
using BenchmarkDotNet.Attributes;
using NodaTime;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Queues;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;

namespace Rasm.RhinoCommon.Benchmarks.Render.Queues;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Render")]
public class QueuedJobBenchmarks {
    private const int Frames = 60;
    private static readonly Instant s_start = Instant.FromUnixTimeSeconds(0);
    private Seq<WorkItem<JsonElement, JsonElement>> _items;

    [Params(32, 256)]
    public int Jobs { get; init; }

    [GlobalSetup]
    public void Prepare() {
        EncodedBytes work = StoreCodec.Json<int>(JsonSerializerOptions.Default).Encode(1).ThrowIfFail();
        WorkerId studio = new("studio", 1, s_start);
        Seq<QueuedFrame> rendered = toSeq(Range(0, Frames))
            .Map(index => new QueuedFrame(SequenceNumber.From(index).ThrowIfFail(), studio, s_start) { Render = NodaTime.Duration.FromMinutes(1) }).Strict();
        _items = toSeq(Range(0, Jobs)).Map(index => {
            WorkId id = WorkId.Create(Guid.CreateVersion7(DateTimeOffset.UnixEpoch.AddSeconds(index)));
            bool saved = index % 2 is 0;
            QueuedJob job = new("Study", 1, "View", Frames, work);
            return new WorkItem<JsonElement, JsonElement>(id, RenderProgram.Partition("Study", 1), saved ? WorkStatus.Completed : WorkStatus.Ready,
                RenderQueue.Encoded(job),
                saved ? Some(RenderQueue.Encoded(job with { Started = Some(s_start), Rendered = rendered })) : None,
                None, None, 1, int.MaxValue, 0, s_start, s_start, None);
        }).Strict();
        Verify();
    }

    [Benchmark]
    public Seq<QueuedJob> Of() => QueueForecast.Of(_items, s_start, [RenderProgram.Partition("Study", 1)]);

    [GlobalCleanup]
    public void Verify()
        => DigestValidator.Require(nameof(Of), Of().Choose(static job => job.Finishes).Fold(s_start, static (last, at) => Instant.Max(last, at))
            == s_start + NodaTime.Duration.FromMinutes((long)Frames * (Jobs / 2)));
}
