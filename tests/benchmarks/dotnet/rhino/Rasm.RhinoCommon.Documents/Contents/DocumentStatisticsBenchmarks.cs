using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Contents;

namespace Rasm.RhinoCommon.Documents.Benchmarks.Contents;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Contents")]
public class DocumentStatisticsBenchmarks {
    private RhinoBenchHost.Scope? _scope;
    private IO<DocumentStatistics>? _read;
    private int _objects;
    private int _placements;
    private ulong _expected;

    [Params(256, 1_024, 4_096, 16_384)]
    public int Curves { get; init; }

    [Params(0, 32)]
    public int InstancesPerBlock { get; init; }

    [BenchmarkCancellation]
    public CancellationToken Cancellation { get; init; }

    [GlobalSetup]
    public void Prepare()
        => _scope = RhinoBenchHost.OpenSession(RhinoBenchHost.HeadlessDocument, (document, cancellation) => {
            SceneSpec scene = new(CurveCount: Curves, InstancesPerBlock: InstancesPerBlock);
            _placements = scene.BlockDefinitionCount * scene.InstancesPerBlock;
            int visible = scene.CurveCount + scene.SurfaceCount + scene.BrepCount + (scene.MeshResolution > 0 ? 1 : 0) + _placements;
            _objects = visible + scene.BlockDefinitionCount * scene.ObjectsPerBlock;
            SceneSummary populated = RhinoBenchHost.OnMainThread(() => DeterministicFixtures.PopulateScene(document, scene));
            DigestValidator.Require(nameof(Prepare), populated.ObjectCount == visible);
            _read = DocumentStatistics.Read(document);
            _expected = Digest(RhinoBenchHost.Run(_read, cancellation));
        }, Cancellation).Scope;

    [Benchmark]
    public DocumentStatistics Read() => RhinoBenchHost.Run(DigestValidator.Required(_read));

    [GlobalCleanup]
    public void Verify() => RhinoBenchHost.CloseSession(ref _scope, IO.lift(() => DigestValidator.Required(_read)).Flatten()
        .Bind(statistics => IO.lift(() => DigestValidator.RequireEqual(nameof(Read), _expected, Digest(statistics)))));

    private ulong Digest(DocumentStatistics statistics) {
        DigestValidator.Require(nameof(Read), statistics.ObjectCount == _objects && statistics.PlacementCount == _placements
            && Enumerable.Sum(statistics.LayerUsage.Values) == _objects && statistics.MemoryEstimate > 0);
        ulong[] summary = [
            (ulong)statistics.ObjectCount,
            (ulong)statistics.PlacementCount,
            (ulong)statistics.LayerLevelCount,
            statistics.MemoryEstimate,
            .. statistics.Kinds.AsIterable().OrderBy(static pair => (uint)pair.Key).Select(static pair => ((ulong)(uint)pair.Key << 32) | (uint)pair.Value),
            .. statistics.LayerUsage.AsIterable().OrderBy(static pair => pair.Key).Select(static pair => (ulong)pair.Value),
        ];
        return DigestValidator.RequireNonZeroDigest(nameof(Read), DigestValidator.HashSpan(summary));
    }
}
