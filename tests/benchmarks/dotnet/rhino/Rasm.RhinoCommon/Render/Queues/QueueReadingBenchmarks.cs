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
public class QueueReadingBenchmarks {
    private const int Frames = 60;
    private static readonly Instant s_start = Instant.FromUnixTimeSeconds(0);
    private Seq<WorkItem<JsonElement, JsonElement>> _items;

    [Params(32, 256)]
    public int Jobs { get; init; }

    [GlobalSetup]
    public void Prepare() {
        WorkerId author = new("studio", 1, s_start);
        EncodedBytes work = StoreCodec.Json<int>(JsonSerializerOptions.Default).Encode(1).ThrowIfFail();
        FrameTiming timing = new(NodaTime.Duration.FromSeconds(1), NodaTime.Duration.FromSeconds(58), NodaTime.Duration.FromSeconds(1));
        Seq<FrameReceipt> receipts = toSeq(Range(0, Frames)).Map(index => new FrameReceipt(SequenceNumber.From(index).ToOption(), Some(timing))).Strict();
        _items = toSeq(Range(0, Jobs)).Map(index => {
            WorkId id = WorkId.From(Guid.CreateVersion7(DateTimeOffset.UnixEpoch.AddSeconds(index)));
            bool saved = index % 2 is 0;
            return new WorkItem<JsonElement, JsonElement>(id, RenderWork.Partition("Study", 1), saved ? WorkStatus.Completed : WorkStatus.Ready,
                RenderQueue.Encoded(new JobRecord(Guid.Empty, "Study", 1, "View", Frames, 1d, 1u, author, work)),
                saved ? Some(RenderQueue.Encoded(new JobCheckpoint(s_start, new JobProgress(id.To(), receipts)))) : None,
                None, None, 1, int.MaxValue, 0, s_start, s_start, None);
        }).Strict();
        Verify();
    }

    [Benchmark]
    public QueueReading Of() => QueueReading.Of(_items, s_start, [RenderWork.Partition("Study", 1)]);

    [GlobalCleanup]
    public void Verify()
        => DigestValidator.Require(nameof(Of), Of().Jobs.Choose(static job => job.Finishes).Fold(s_start, static (last, at) => Instant.Max(last, at))
            == s_start + NodaTime.Duration.FromMinutes((long)Frames * (Jobs / 2)));
}
