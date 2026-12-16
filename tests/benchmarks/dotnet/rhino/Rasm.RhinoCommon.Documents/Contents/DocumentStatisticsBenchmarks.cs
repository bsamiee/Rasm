using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Contents;
using Rhino;

namespace Rasm.RhinoCommon.Documents.Benchmarks.Contents;

[BenchmarkCategory("Contents")]
public class DocumentStatisticsBenchmarks {
    private RhinoDoc? _document;
    private IO<DocumentStatistics>? _read;
    private int _objects;
    private int _placements;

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
            Validate();
        } catch {
            _ = RhinoBenchHost.CloseDocument(document);
            throw;
        }
    }

    [Benchmark]
    public DocumentStatistics Read() => RhinoBenchHost.Run(DigestValidator.Required(_read));

    [GlobalCleanup]
    public void Verify() {
        try {
            Validate();
        } finally {
            _ = Optional(_document).Map(RhinoBenchHost.CloseDocument);
        }
    }

    private void Validate() {
        DocumentStatistics statistics = Read();
        DigestValidator.Require(nameof(Read), statistics.ObjectCount == _objects && statistics.PlacementCount == _placements
            && Enumerable.Sum(statistics.LayerUsage.Values) == _objects && statistics.MemoryEstimate > 0);
    }
}
