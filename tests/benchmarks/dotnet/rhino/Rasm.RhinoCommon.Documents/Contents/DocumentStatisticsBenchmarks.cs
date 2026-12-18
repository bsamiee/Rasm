using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Contents;
using Rhino;

namespace Rasm.RhinoCommon.Documents.Benchmarks.Contents;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Contents")]
public class DocumentStatisticsBenchmarks {
    private RhinoDoc? _document;
    private IO<DocumentStatistics>? _read;
    private int _objects;
    private int _placements;
    private ulong _expected;

    [Params(256, 1_024, 4_096, 16_384)]
    public int Curves { get; init; }

    [Params(0, 32)]
    public int InstancesPerBlock { get; init; }

    [GlobalSetup]
    public void Prepare() {
        RhinoDoc document = RhinoBenchHost.OpenHeadlessDocument();
        _document = document;
        SceneSpec scene = new(CurveCount: Curves, InstancesPerBlock: InstancesPerBlock);
        try {
            _objects = RhinoBenchHost.OnMainThread(() => DeterministicFixtures.PopulateScene(document, scene).ObjectCount
                + document.InstanceDefinitions.GetList(ignoreDeleted: true).Sum(static definition => definition.ObjectCount));
            _placements = scene.BlockDefinitionCount * scene.InstancesPerBlock;
            _read = DocumentStatistics.Read(document);
            _expected = Digest();
        } catch {
            _ = Optional(Interlocked.Exchange(ref _document, value: null)).Map(RhinoBenchHost.CloseDocument);
            throw;
        }
    }

    [Benchmark]
    public DocumentStatistics Read() => RhinoBenchHost.Run(DigestValidator.Required(_read));

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(nameof(Read), _expected, Digest());
        } finally {
            _ = Optional(Interlocked.Exchange(ref _document, value: null)).Map(RhinoBenchHost.CloseDocument);
        }
    }

    private ulong Digest() {
        DocumentStatistics statistics = Read();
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
        return DigestValidator.RequireNonZeroDigest(nameof(Read), DigestValidator.HashSpan<ulong>(summary));
    }
}
